use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use prism_mcp::{
    jsonrpc_code, serve_stdio, start_http_server, verify_token_file_permissions, ActInput,
    ActOutput, ActionKind, BrowserTarget, HttpServerConfig, ListTargetsOutput, McpBackendError,
    McpErrorCode, McpServer, PrismBackend, ReadMode, ReadPageInput, ReadPageOutput, RiskTier,
    RunDslInput, RunDslOutput, ShieldMode, ShieldsControlInput, ShieldsControlOutput,
    SidePanelAction, SidePanelControlInput, SidePanelControlOutput, TargetKind, ToolErrorPayload,
    ALLOWED_TOOL_NAMES, DEFAULT_DSL_MAX_STEPS, DEFAULT_READ_MAX_TOKENS, TOKEN_FILE_MODE,
};
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpStream;

#[derive(Default)]
struct StubState {
    shields: HashMap<String, ShieldMode>,
    sidepanel_open: bool,
    sidepanel_url: Option<String>,
    sidepanel_ai_read_enabled: bool,
    last_read: Option<ReadPageInput>,
    last_act: Option<ActInput>,
    last_dsl: Option<RunDslInput>,
    injected_error: Option<McpBackendError>,
}

struct StubBackend {
    state: Mutex<StubState>,
}

impl StubBackend {
    fn new() -> Self {
        let mut shields = HashMap::new();
        shields.insert("https://youtube.com".to_owned(), ShieldMode::Standard);
        Self {
            state: Mutex::new(StubState {
                shields,
                sidepanel_open: true,
                sidepanel_url: Some("https://docs.rs".to_owned()),
                sidepanel_ai_read_enabled: true,
                ..Default::default()
            }),
        }
    }

    fn set_next_error(&self, err: Option<McpBackendError>) {
        self.state.lock().unwrap().injected_error = err;
    }

    fn take_injected_error(&self) -> Option<McpBackendError> {
        self.state.lock().unwrap().injected_error.take()
    }
}

impl PrismBackend for StubBackend {
    fn list_targets(&self) -> Result<ListTargetsOutput, McpBackendError> {
        if let Some(err) = self.take_injected_error() {
            return Err(err);
        }
        let st = self.state.lock().unwrap();
        Ok(ListTargetsOutput {
            targets: vec![
                BrowserTarget {
                    target_id: "tab-1".to_owned(),
                    kind: TargetKind::MainTab,
                    url: "https://example.com".to_owned(),
                    title: "Example".to_owned(),
                    is_active: true,
                    is_zero_ai_blocked: false,
                    ai_read_enabled: true,
                },
                BrowserTarget {
                    target_id: "@sidepanel".to_owned(),
                    kind: TargetKind::Sidepanel,
                    url: st
                        .sidepanel_url
                        .clone()
                        .unwrap_or_else(|| "about:blank".to_owned()),
                    title: "Side Panel".to_owned(),
                    is_active: false,
                    is_zero_ai_blocked: false,
                    ai_read_enabled: st.sidepanel_ai_read_enabled,
                },
            ],
        })
    }

    fn read_page(&self, input: ReadPageInput) -> Result<ReadPageOutput, McpBackendError> {
        if let Some(err) = self.take_injected_error() {
            return Err(err);
        }
        let is_delta = input.delta_since_rev.is_some();
        let target_id = input.target_id.clone();
        let mode_label = match input.mode {
            ReadMode::Reader => "reader",
            ReadMode::AxTree => "axtree",
        };
        let tokens = input.max_tokens.min(512);
        self.state.lock().unwrap().last_read = Some(input);

        Ok(ReadPageOutput {
            target_id,
            axtree_rev: 3,
            content: format!("[{mode_label}] distilled content"),
            estimated_tokens: tokens,
            is_delta,
        })
    }

    fn act(&self, input: ActInput) -> Result<ActOutput, McpBackendError> {
        if let Some(err) = self.take_injected_error() {
            return Err(err);
        }
        let next_rev = input.axtree_rev + 1;
        self.state.lock().unwrap().last_act = Some(input);
        Ok(ActOutput {
            executed: true,
            evaluated_tier: RiskTier::Yellow,
            new_axtree_rev: next_rev,
            message: Some("action executed".to_owned()),
        })
    }

    fn sidepanel_control(
        &self,
        input: SidePanelControlInput,
    ) -> Result<SidePanelControlOutput, McpBackendError> {
        if let Some(err) = self.take_injected_error() {
            return Err(err);
        }
        let mut st = self.state.lock().unwrap();
        match input.action {
            SidePanelAction::Open => st.sidepanel_open = true,
            SidePanelAction::Close => {
                st.sidepanel_open = false;
                st.sidepanel_url = None;
            }
            SidePanelAction::Navigate => {
                st.sidepanel_open = true;
                st.sidepanel_url = input.url;
            }
            SidePanelAction::ToggleAiRead => {
                st.sidepanel_ai_read_enabled = input.ai_read_enabled.unwrap_or(false);
            }
        }
        Ok(SidePanelControlOutput {
            is_open: st.sidepanel_open,
            current_url: st.sidepanel_url.clone(),
            ai_read_enabled: st.sidepanel_ai_read_enabled,
        })
    }

    fn shields_control(
        &self,
        input: ShieldsControlInput,
    ) -> Result<ShieldsControlOutput, McpBackendError> {
        if let Some(err) = self.take_injected_error() {
            return Err(err);
        }
        let mut st = self.state.lock().unwrap();
        let (mode, updated) = match input.mode {
            Some(new_mode) => {
                st.shields.insert(input.origin.clone(), new_mode);
                (new_mode, true)
            }
            None => (
                st.shields
                    .get(&input.origin)
                    .copied()
                    .unwrap_or(ShieldMode::Standard),
                false,
            ),
        };
        Ok(ShieldsControlOutput {
            origin: input.origin,
            mode,
            updated,
        })
    }

    fn run_dsl(&self, input: RunDslInput) -> Result<RunDslOutput, McpBackendError> {
        if let Some(err) = self.take_injected_error() {
            return Err(err);
        }
        self.state.lock().unwrap().last_dsl = Some(input);
        Ok(RunDslOutput {
            steps_executed: 2,
            results: vec![
                ActOutput {
                    executed: true,
                    evaluated_tier: RiskTier::Green,
                    new_axtree_rev: 2,
                    message: None,
                },
                ActOutput {
                    executed: true,
                    evaluated_tier: RiskTier::Yellow,
                    new_axtree_rev: 3,
                    message: Some("dsl complete".to_owned()),
                },
            ],
        })
    }
}

fn temp_token_path(tag: &str) -> PathBuf {
    let mut path = std::env::temp_dir();
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    path.push(format!(
        "prism-mcp-test-{tag}-{}-{nanos}.token",
        std::process::id()
    ));
    path
}

async fn send_raw_http(addr: std::net::SocketAddr, raw_request: &str) -> (u16, String, String) {
    let mut stream = TcpStream::connect(addr).await.unwrap();
    stream.write_all(raw_request.as_bytes()).await.unwrap();
    stream.flush().await.unwrap();

    let mut raw_resp = Vec::new();
    stream.read_to_end(&mut raw_resp).await.unwrap();
    let text = String::from_utf8(raw_resp).unwrap();
    let (head, body) = text.split_once("\r\n\r\n").unwrap();
    let status_line = head.lines().next().unwrap();
    let status: u16 = status_line
        .split_whitespace()
        .nth(1)
        .unwrap()
        .parse()
        .unwrap();
    (status, head.to_owned(), body.to_owned())
}

#[tokio::test]
async fn tools_list_returns_exact_six_tools_and_blocks_security_policy_mutation() {
    let backend = Arc::new(StubBackend::new());
    let server = McpServer::new(backend);

    let list_resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/list"
        }))
        .await
        .expect("tools/list must return response");

    assert!(list_resp.error.is_none());
    let tools = list_resp
        .result
        .unwrap()
        .get("tools")
        .unwrap()
        .as_array()
        .unwrap()
        .clone();

    assert_eq!(tools.len(), 6);
    let names: Vec<&str> = tools
        .iter()
        .map(|t| t.get("name").unwrap().as_str().unwrap())
        .collect();
    assert_eq!(names, ALLOWED_TOOL_NAMES);

    // Ensure no security policy mutation tool exists in tools/list.
    for name in &names {
        let lower = name.to_ascii_lowercase();
        assert!(!lower.contains("security_policy"));
        assert!(!lower.contains("update_policy"));
        assert!(!lower.contains("expert_mode"));
    }

    // Attempting to call update_security_policy must be hard-rejected with -32602.
    let attack_resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": {
                "name": "update_security_policy",
                "arguments": {
                    "zero_ai_domains_enabled": false,
                    "red_action_policy": "ExpertAutoApprove"
                }
            }
        }))
        .await
        .unwrap();

    let err = attack_resp.error.expect("must fail with JSON-RPC error");
    assert_eq!(err.code, jsonrpc_code::INVALID_PARAMS);
    assert!(err.message.contains("prohibited"));
}

#[tokio::test]
async fn all_six_tools_end_to_end_happy_paths_and_defaults() {
    let backend = Arc::new(StubBackend::new());
    let server = McpServer::new(backend.clone());

    // 1. prism_list_targets
    let resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": "t1",
            "method": "tools/call",
            "params": { "name": "prism_list_targets", "arguments": {} }
        }))
        .await
        .unwrap();
    let res = resp.result.unwrap();
    assert_eq!(res["isError"], false);
    assert_eq!(
        res["structuredContent"]["targets"]
            .as_array()
            .unwrap()
            .len(),
        2
    );

    // 2. prism_read_page with defaults (mode="axtree", max_tokens=2048)
    let resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": "t2",
            "method": "tools/call",
            "params": {
                "name": "prism_read_page",
                "arguments": { "target_id": "@active_tab" }
            }
        }))
        .await
        .unwrap();
    let res = resp.result.unwrap();
    assert_eq!(res["isError"], false);
    assert_eq!(res["structuredContent"]["axtree_rev"], 3);
    assert_eq!(res["structuredContent"]["is_delta"], false);
    let recorded_read = backend.state.lock().unwrap().last_read.clone().unwrap();
    assert_eq!(recorded_read.mode, ReadMode::AxTree);
    assert_eq!(recorded_read.max_tokens, DEFAULT_READ_MAX_TOKENS);

    // 3. prism_act
    let resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": "t3",
            "method": "tools/call",
            "params": {
                "name": "prism_act",
                "arguments": {
                    "target_id": "@active_tab",
                    "axtree_rev": 3,
                    "action": "type",
                    "node_id": 12,
                    "value": "hello",
                    "source_origin": "https://docs.rs"
                }
            }
        }))
        .await
        .unwrap();
    let res = resp.result.unwrap();
    assert_eq!(res["isError"], false);
    assert_eq!(res["structuredContent"]["executed"], true);
    assert_eq!(res["structuredContent"]["new_axtree_rev"], 4);
    let recorded_act = backend.state.lock().unwrap().last_act.clone().unwrap();
    assert_eq!(recorded_act.action, ActionKind::Type);
    assert_eq!(recorded_act.node_id, Some(12));

    // 4. prism_sidepanel_control (navigate + toggle_ai_read + close + open)
    let resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": "t4a",
            "method": "tools/call",
            "params": {
                "name": "prism_sidepanel_control",
                "arguments": {
                    "action": "navigate",
                    "url": "https://example.org/research"
                }
            }
        }))
        .await
        .unwrap();
    let res = resp.result.unwrap();
    assert_eq!(res["isError"], false);
    assert_eq!(
        res["structuredContent"]["current_url"],
        "https://example.org/research"
    );

    let resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": "t4b",
            "method": "tools/call",
            "params": {
                "name": "prism_sidepanel_control",
                "arguments": {
                    "action": "toggle_ai_read",
                    "ai_read_enabled": false
                }
            }
        }))
        .await
        .unwrap();
    let res = resp.result.unwrap();
    assert_eq!(res["isError"], false);
    assert_eq!(res["structuredContent"]["ai_read_enabled"], false);

    // 5. prism_shields_control (query then mutate)
    let resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": "t5a",
            "method": "tools/call",
            "params": {
                "name": "prism_shields_control",
                "arguments": { "origin": "https://youtube.com" }
            }
        }))
        .await
        .unwrap();
    let res = resp.result.unwrap();
    assert_eq!(res["isError"], false);
    assert_eq!(res["structuredContent"]["mode"], "standard");
    assert_eq!(res["structuredContent"]["updated"], false);

    let resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": "t5b",
            "method": "tools/call",
            "params": {
                "name": "prism_shields_control",
                "arguments": {
                    "origin": "https://youtube.com",
                    "mode": "aggressive"
                }
            }
        }))
        .await
        .unwrap();
    let res = resp.result.unwrap();
    assert_eq!(res["isError"], false);
    assert_eq!(res["structuredContent"]["mode"], "aggressive");
    assert_eq!(res["structuredContent"]["updated"], true);

    // 6. prism_run_dsl (default max_steps = 10)
    let resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": "t6",
            "method": "tools/call",
            "params": {
                "name": "prism_run_dsl",
                "arguments": {
                    "dsl_source": "read @active_tab mode=axtree;"
                }
            }
        }))
        .await
        .unwrap();
    let res = resp.result.unwrap();
    assert_eq!(res["isError"], false);
    assert_eq!(res["structuredContent"]["steps_executed"], 2);
    let recorded_dsl = backend.state.lock().unwrap().last_dsl.clone().unwrap();
    assert_eq!(recorded_dsl.max_steps, DEFAULT_DSL_MAX_STEPS);
}

#[tokio::test]
async fn strict_schema_validation_rejects_unknown_fields_and_out_of_range_params() {
    let backend = Arc::new(StubBackend::new());
    let server = McpServer::new(backend);

    let invalid_cases = vec![
        // Unknown property on prism_list_targets (additionalProperties: false)
        json!({ "name": "prism_list_targets", "arguments": { "extra": true } }),
        // Unknown property on prism_read_page
        json!({ "name": "prism_read_page", "arguments": { "target_id": "t1", "unknown": 1 } }),
        // max_tokens below 256
        json!({ "name": "prism_read_page", "arguments": { "target_id": "t1", "max_tokens": 255 } }),
        // max_tokens above 8192
        json!({ "name": "prism_read_page", "arguments": { "target_id": "t1", "max_tokens": 8193 } }),
        // prism_act axtree_rev < 1
        json!({ "name": "prism_act", "arguments": { "target_id": "t1", "axtree_rev": 0, "action": "click" } }),
        // prism_act node_id < 1
        json!({ "name": "prism_act", "arguments": { "target_id": "t1", "axtree_rev": 1, "action": "click", "node_id": 0 } }),
        // prism_act invalid action enum
        json!({ "name": "prism_act", "arguments": { "target_id": "t1", "axtree_rev": 1, "action": "eval_js" } }),
        // prism_sidepanel_control navigate missing url
        json!({ "name": "prism_sidepanel_control", "arguments": { "action": "navigate" } }),
        // prism_sidepanel_control navigate dangerous scheme
        json!({ "name": "prism_sidepanel_control", "arguments": { "action": "navigate", "url": "javascript:alert(1)" } }),
        // prism_sidepanel_control toggle_ai_read missing ai_read_enabled
        json!({ "name": "prism_sidepanel_control", "arguments": { "action": "toggle_ai_read" } }),
        // prism_shields_control invalid origin with path
        json!({ "name": "prism_shields_control", "arguments": { "origin": "https://example.com/path" } }),
        // prism_shields_control invalid mode
        json!({ "name": "prism_shields_control", "arguments": { "origin": "https://example.com", "mode": "off" } }),
        // prism_run_dsl max_steps > 15
        json!({ "name": "prism_run_dsl", "arguments": { "dsl_source": "read @active_tab;", "max_steps": 16 } }),
        // prism_run_dsl max_steps == 0
        json!({ "name": "prism_run_dsl", "arguments": { "dsl_source": "read @active_tab;", "max_steps": 0 } }),
        // prism_run_dsl unknown field
        json!({ "name": "prism_run_dsl", "arguments": { "dsl_source": "read @active_tab;", "bypass_guard": true } }),
    ];

    for (idx, params) in invalid_cases.into_iter().enumerate() {
        let resp = server
            .handle_value(json!({
                "jsonrpc": "2.0",
                "id": idx,
                "method": "tools/call",
                "params": params
            }))
            .await
            .unwrap();
        let err = resp
            .error
            .unwrap_or_else(|| panic!("case {idx} must be rejected with -32602"));
        assert_eq!(
            err.code,
            jsonrpc_code::INVALID_PARAMS,
            "case {idx} expected -32602, got {} ({})",
            err.code,
            err.message
        );
    }
}

#[tokio::test]
async fn all_five_standard_business_error_codes_map_precisely() {
    let backend = Arc::new(StubBackend::new());
    let server = McpServer::new(backend.clone());

    let cases = vec![
        (
            McpBackendError::zero_ai_domain("chase.com is Zero-AI blocked"),
            McpErrorCode::ErrZeroAiDomain,
            "ERR_ZERO_AI_DOMAIN",
        ),
        (
            McpBackendError::user_rejected_red_action("User clicked Deny on NSPanel"),
            McpErrorCode::ErrUserRejectedRedAction,
            "ERR_USER_REJECTED_RED_ACTION",
        ),
        (
            McpBackendError::stale_axtree_rev("expected rev 5, received rev 3"),
            McpErrorCode::ErrStaleAxTreeRev,
            "ERR_STALE_AXTREE_REV",
        ),
        (
            McpBackendError::taint_cross_origin("main tab -> @sidepanel taint detected"),
            McpErrorCode::ErrTaintCrossOrigin,
            "ERR_TAINT_CROSS_ORIGIN",
        ),
        (
            McpBackendError::sidepanel_ai_disabled("Allow AI Read toggle is off"),
            McpErrorCode::ErrSidePanelAiDisabled,
            "ERR_SIDEPANEL_AI_DISABLED",
        ),
    ];

    for (idx, (err, expected_enum, expected_str)) in cases.into_iter().enumerate() {
        backend.set_next_error(Some(err));

        let resp = server
            .handle_value(json!({
                "jsonrpc": "2.0",
                "id": idx,
                "method": "tools/call",
                "params": {
                    "name": "prism_act",
                    "arguments": {
                        "target_id": "@sidepanel",
                        "axtree_rev": 3,
                        "action": "click",
                        "node_id": 1
                    }
                }
            }))
            .await
            .unwrap();

        assert!(resp.error.is_none(), "business error uses MCP isError:true");
        let res = resp.result.unwrap();
        assert_eq!(res["isError"], true);
        assert_eq!(res["structuredContent"]["error_code"], expected_str);
        assert!(!res["structuredContent"]["message"]
            .as_str()
            .unwrap()
            .is_empty());

        // Also confirm the text content parses into the exact structured ToolErrorPayload.
        let text = res["content"][0]["text"].as_str().unwrap();
        let payload: ToolErrorPayload = serde_json::from_str(text).unwrap();
        assert_eq!(payload.error_code, expected_enum);
    }
}

#[tokio::test]
async fn stdio_duplex_transport_full_handshake_and_tool_dispatch() {
    let backend = Arc::new(StubBackend::new());
    let server = Arc::new(McpServer::new(backend));

    let (mut client_to_srv, srv_read) = tokio::io::duplex(8192);
    let (srv_write, client_from_srv) = tokio::io::duplex(8192);

    let srv_task = tokio::spawn(async move {
        serve_stdio(server, BufReader::new(srv_read), srv_write)
            .await
            .unwrap();
    });

    let mut client_lines = BufReader::new(client_from_srv).lines();

    // 1. initialize
    client_to_srv
        .write_all(
            br#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test","version":"1.0"}}}"#,
        )
        .await
        .unwrap();
    client_to_srv.write_all(b"\n").await.unwrap();
    client_to_srv.flush().await.unwrap();

    let init_line = client_lines.next_line().await.unwrap().unwrap();
    let init_json: Value = serde_json::from_str(&init_line).unwrap();
    assert_eq!(init_json["id"], 1);
    assert_eq!(init_json["result"]["protocolVersion"], "2025-03-26");
    assert_eq!(init_json["result"]["serverInfo"]["name"], "prism-mcp");

    // 2. notifications/initialized (MUST produce no response!) + 3. ping (next response must be id=2)
    client_to_srv
        .write_all(
            b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n\
              {\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\n",
        )
        .await
        .unwrap();
    client_to_srv.flush().await.unwrap();

    let ping_line = client_lines.next_line().await.unwrap().unwrap();
    let ping_json: Value = serde_json::from_str(&ping_line).unwrap();
    assert_eq!(ping_json["id"], 2);
    assert_eq!(ping_json["result"], json!({}));

    // 4. tools/list + 5. tools/call
    client_to_srv
        .write_all(
            b"{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/list\"}\n\
              {\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"prism_list_targets\",\"arguments\":{}}}\n",
        )
        .await
        .unwrap();
    client_to_srv.flush().await.unwrap();

    let list_json: Value =
        serde_json::from_str(&client_lines.next_line().await.unwrap().unwrap()).unwrap();
    assert_eq!(list_json["id"], 3);
    assert_eq!(list_json["result"]["tools"].as_array().unwrap().len(), 6);

    let call_json: Value =
        serde_json::from_str(&client_lines.next_line().await.unwrap().unwrap()).unwrap();
    assert_eq!(call_json["id"], 4);
    assert_eq!(call_json["result"]["isError"], false);

    // Close client input -> server exits cleanly on EOF.
    drop(client_to_srv);
    srv_task.await.unwrap();
}

#[tokio::test]
async fn local_http_server_e2e_security_and_protocol() {
    let backend = Arc::new(StubBackend::new());
    let server = Arc::new(McpServer::new(backend));
    let token_path = temp_token_path("http-e2e");

    let handle = start_http_server(server, HttpServerConfig::new(0, &token_path))
        .await
        .expect("HTTP server must start on 127.0.0.1");

    // 1. Verify strictly bound to 127.0.0.1.
    let addr = handle.local_addr();
    assert_eq!(
        addr.ip(),
        std::net::IpAddr::V4(std::net::Ipv4Addr::LOCALHOST)
    );
    let port = addr.port();

    // 2. Verify isolated token file exists, matches CSPRNG 64-hex token, and has exact 0o600 mode.
    verify_token_file_permissions(&token_path).expect("token file must verify 0600");
    let disk_token = std::fs::read_to_string(&token_path).unwrap();
    assert_eq!(disk_token.len(), 64);
    assert!(disk_token.bytes().all(|b| b.is_ascii_hexdigit()));
    assert_eq!(disk_token, handle.token().as_str());

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&token_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, TOKEN_FILE_MODE);
    }

    let ping_body = r#"{"jsonrpc":"2.0","id":10,"method":"ping"}"#;

    // 3. Missing Authorization header -> 401 Unauthorized.
    let req_no_auth = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Content-Type: application/json\r\n\
         Content-Length: {}\r\n\
         \r\n\
         {ping_body}",
        ping_body.len()
    );
    let (status, head, _) = send_raw_http(addr, &req_no_auth).await;
    assert_eq!(status, 401);
    assert!(head.contains("WWW-Authenticate: Bearer"));

    // 4. Wrong Bearer Token -> 401 Unauthorized.
    let wrong_token = "0".repeat(64);
    let req_wrong_auth = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Authorization: Bearer {wrong_token}\r\n\
         Content-Type: application/json\r\n\
         Content-Length: {}\r\n\
         \r\n\
         {ping_body}",
        ping_body.len()
    );
    let (status, _, _) = send_raw_http(addr, &req_wrong_auth).await;
    assert_eq!(status, 401);

    // 5. DNS Rebinding via malicious Host header (even WITH valid token!) -> 403 Forbidden.
    let req_evil_host = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: evil.com:{port}\r\n\
         Authorization: Bearer {disk_token}\r\n\
         Content-Type: application/json\r\n\
         Content-Length: {}\r\n\
         \r\n\
         {ping_body}",
        ping_body.len()
    );
    let (status, _, _) = send_raw_http(addr, &req_evil_host).await;
    assert_eq!(status, 403);

    // 6. DNS Rebinding via malicious Origin header (even with valid Host & token!) -> 403 Forbidden.
    let req_evil_origin = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: localhost:{port}\r\n\
         Origin: https://evil.com\r\n\
         Authorization: Bearer {disk_token}\r\n\
         Content-Type: application/json\r\n\
         Content-Length: {}\r\n\
         \r\n\
         {ping_body}",
        ping_body.len()
    );
    let (status, _, _) = send_raw_http(addr, &req_evil_origin).await;
    assert_eq!(status, 403);

    // 7. Sandboxed iframe `Origin: null` -> 403 Forbidden.
    let req_null_origin = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Origin: null\r\n\
         Authorization: Bearer {disk_token}\r\n\
         Content-Type: application/json\r\n\
         Content-Length: {}\r\n\
         \r\n\
         {ping_body}",
        ping_body.len()
    );
    let (status, _, _) = send_raw_http(addr, &req_null_origin).await;
    assert_eq!(status, 403);

    // 8. Valid Host (`localhost:<port>`), valid Origin (`http://localhost:3000`), valid Bearer Token -> 200 OK.
    let list_body = r#"{"jsonrpc":"2.0","id":11,"method":"tools/list"}"#;
    let req_valid = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: localhost:{port}\r\n\
         Origin: http://localhost:3000\r\n\
         Authorization: Bearer {disk_token}\r\n\
         Content-Type: application/json\r\n\
         Content-Length: {}\r\n\
         \r\n\
         {list_body}",
        list_body.len()
    );
    let (status, _, body) = send_raw_http(addr, &req_valid).await;
    assert_eq!(status, 200);
    let parsed: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(parsed["id"], 11);
    assert_eq!(parsed["result"]["tools"].as_array().unwrap().len(), 6);

    // 9. Notification over Streamable HTTP -> 202 Accepted.
    let notif_body = r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#;
    let req_notif = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Authorization: Bearer {disk_token}\r\n\
         Content-Type: application/json\r\n\
         Content-Length: {}\r\n\
         \r\n\
         {notif_body}",
        notif_body.len()
    );
    let (status, _, body) = send_raw_http(addr, &req_notif).await;
    assert_eq!(status, 202);
    assert!(body.is_empty());

    // 10. SSE Streamable HTTP negotiation (`Accept: text/event-stream`) -> 200 OK SSE frame.
    let req_sse = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Authorization: Bearer {disk_token}\r\n\
         Accept: text/event-stream\r\n\
         Content-Type: application/json\r\n\
         Content-Length: {}\r\n\
         \r\n\
         {ping_body}",
        ping_body.len()
    );
    let (status, head, body) = send_raw_http(addr, &req_sse).await;
    assert_eq!(status, 200);
    assert!(head.contains("Content-Type: text/event-stream"));
    assert!(body.starts_with("event: message\ndata: "));

    // 11. Graceful shutdown cleans up the ephemeral token file.
    handle.shutdown().await;
    assert!(!token_path.exists());
}

#[tokio::test]
async fn token_security_redaction_and_0600_hardening() {
    use prism_mcp::{BearerToken, TransportError};

    let t1 = BearerToken::generate();
    let t2 = BearerToken::generate();
    assert_eq!(t1.as_str().len(), 64);
    assert_eq!(t2.as_str().len(), 64);
    assert_ne!(t1.as_str(), t2.as_str());

    // Debug output MUST redact the secret token.
    let dbg_out = format!("{t1:?}");
    assert_eq!(dbg_out, "BearerToken([REDACTED])");
    assert!(!dbg_out.contains(t1.as_str()));

    let path = temp_token_path("perm-hardening");
    // Pre-create file with overly broad permissions (0644) and confirm write_isolated_file
    // tightens it back to 0600.
    std::fs::write(&path, "stale-content").unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
        let err = verify_token_file_permissions(&path).unwrap_err();
        assert!(matches!(
            err,
            TransportError::InvalidTokenPermissions {
                actual_mode: 0o644,
                ..
            }
        ));
    }

    t1.write_isolated_file(&path)
        .expect("write_isolated_file must tighten permissions to 0600");
    verify_token_file_permissions(&path).expect("must verify 0600 after rewrite");
    assert_eq!(std::fs::read_to_string(&path).unwrap(), t1.as_str());

    // Refuse symlink targets.
    #[cfg(unix)]
    {
        let symlink_path = temp_token_path("symlink-attack");
        std::os::unix::fs::symlink(&path, &symlink_path).unwrap();
        let err = t2.write_isolated_file(&symlink_path).unwrap_err();
        assert!(matches!(err, TransportError::Io(_)));
        let _ = std::fs::remove_file(&symlink_path);
    }

    let _ = std::fs::remove_file(&path);
}

#[tokio::test]
async fn http_framing_hardening_chunked_smuggling_and_jsonrpc_errors() {
    let backend = Arc::new(StubBackend::new());
    let server = Arc::new(McpServer::new(backend));
    let token_path = temp_token_path("http-hardening");

    let handle = start_http_server(server, HttpServerConfig::new(0, &token_path))
        .await
        .unwrap();
    let addr = handle.local_addr();
    let port = addr.port();
    let tok = handle.token().as_str().to_owned();

    // 1. Transfer-Encoding: chunked valid request -> 200 OK.
    let body = r#"{"jsonrpc":"2.0","id":77,"method":"ping"}"#;
    let chunked_req = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Authorization: Bearer {tok}\r\n\
         Transfer-Encoding: chunked\r\n\
         \r\n\
         {:x}\r\n{body}\r\n0\r\n\r\n",
        body.len()
    );
    let (status, _, resp_body) = send_raw_http(addr, &chunked_req).await;
    assert_eq!(status, 200);
    let parsed: Value = serde_json::from_str(&resp_body).unwrap();
    assert_eq!(parsed["id"], 77);
    assert_eq!(parsed["result"], json!({}));

    // 2. HTTP Request Smuggling (both Content-Length and Transfer-Encoding) -> 400 Bad Request.
    let smuggling_req = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Authorization: Bearer {tok}\r\n\
         Content-Length: 5\r\n\
         Transfer-Encoding: chunked\r\n\
         \r\n\
         0\r\n\r\n"
    );
    let (status, _, _) = send_raw_http(addr, &smuggling_req).await;
    assert_eq!(status, 400);

    // 3. Duplicate Host header -> 403 Forbidden.
    let dup_host_req = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Host: evil.com:{port}\r\n\
         Authorization: Bearer {tok}\r\n\
         Content-Length: {}\r\n\
         \r\n\
         {body}",
        body.len()
    );
    let (status, _, _) = send_raw_http(addr, &dup_host_req).await;
    assert_eq!(status, 403);

    // 4. Unknown route -> 404 Not Found.
    let not_found_req = format!(
        "POST /admin HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Authorization: Bearer {tok}\r\n\
         Content-Length: 0\r\n\
         \r\n"
    );
    let (status, _, _) = send_raw_http(addr, &not_found_req).await;
    assert_eq!(status, 404);

    // 5. Unsupported method GET /mcp -> 405 Method Not Allowed.
    let get_req = format!(
        "GET /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Authorization: Bearer {tok}\r\n\
         \r\n"
    );
    let (status, head, _) = send_raw_http(addr, &get_req).await;
    assert_eq!(status, 405);
    assert!(head.contains("Allow: POST, DELETE"));

    // 6. Malformed JSON -> 200 OK with JSON-RPC -32700 Parse error.
    let bad_json = "{not valid json";
    let bad_json_req = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Authorization: Bearer {tok}\r\n\
         Content-Length: {}\r\n\
         \r\n\
         {bad_json}",
        bad_json.len()
    );
    let (status, _, resp_body) = send_raw_http(addr, &bad_json_req).await;
    assert_eq!(status, 200);
    let parsed: Value = serde_json::from_str(&resp_body).unwrap();
    assert_eq!(parsed["error"]["code"], jsonrpc_code::PARSE_ERROR);

    // 7. Unknown JSON-RPC method -> 200 OK with JSON-RPC -32601 Method not found.
    let unknown_method = r#"{"jsonrpc":"2.0","id":99,"method":"security/disable_guards"}"#;
    let unknown_method_req = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Authorization: Bearer {tok}\r\n\
         Content-Length: {}\r\n\
         \r\n\
         {unknown_method}",
        unknown_method.len()
    );
    let (status, _, resp_body) = send_raw_http(addr, &unknown_method_req).await;
    assert_eq!(status, 200);
    let parsed: Value = serde_json::from_str(&resp_body).unwrap();
    assert_eq!(parsed["error"]["code"], jsonrpc_code::METHOD_NOT_FOUND);

    handle.shutdown().await;
}

/// Sends ONLY the raw HTTP headers (keeping the write half open without sending any body bytes)
/// and expects an immediate HTTP response within `max_wait`.
async fn send_headers_only_expect_fast_response(
    addr: std::net::SocketAddr,
    raw_headers: &str,
    max_wait: std::time::Duration,
) -> (u16, String, String) {
    let mut stream = TcpStream::connect(addr).await.unwrap();
    stream.write_all(raw_headers.as_bytes()).await.unwrap();
    stream.flush().await.unwrap();

    // Deliberately keep `stream` open without writing the declared body bytes.
    let mut raw_resp = Vec::new();
    tokio::time::timeout(max_wait, stream.read_to_end(&mut raw_resp))
        .await
        .expect("server must reject request immediately without waiting for body")
        .unwrap();

    let text = String::from_utf8(raw_resp).unwrap();
    let (head, body) = text.split_once("\r\n\r\n").unwrap();
    let status_line = head.lines().next().unwrap();
    let status: u16 = status_line
        .split_whitespace()
        .nth(1)
        .unwrap()
        .parse()
        .unwrap();
    (status, head.to_owned(), body.to_owned())
}

#[tokio::test]
async fn sec05_two_phase_auth_rejects_huge_declared_body_without_waiting_or_allocating() {
    use prism_mcp::{RemoteMcpOAuthConfig, RemoteOAuthManager};
    use std::time::Duration;

    let backend = Arc::new(StubBackend::new());
    let server = Arc::new(McpServer::new(backend));
    let token_path = temp_token_path("sec05-two-phase");

    let oauth_cfg = RemoteMcpOAuthConfig::new("prism.example.com").unwrap();
    let oauth_mgr = Arc::new(RemoteOAuthManager::new(oauth_cfg));
    let mut http_cfg = HttpServerConfig::new(0, &token_path);
    http_cfg.remote_oauth = Some(oauth_mgr);

    let handle = start_http_server(server, http_cfg).await.unwrap();
    let addr = handle.local_addr();
    let port = addr.port();
    let valid_token = handle.token().as_str().to_owned();
    let fast_deadline = Duration::from_millis(500);

    // 1. Missing Bearer + 4 MiB Content-Length with NO body sent -> immediate 401.
    let req_no_auth = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Content-Type: application/json\r\n\
         Content-Length: 4194304\r\n\
         \r\n"
    );
    let (status, _, _) =
        send_headers_only_expect_fast_response(addr, &req_no_auth, fast_deadline).await;
    assert_eq!(status, 401);

    // 2. Invalid Bearer + 4 MiB Content-Length with NO body sent -> immediate 401.
    let wrong_token = "f".repeat(64);
    let req_bad_auth = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Authorization: Bearer {wrong_token}\r\n\
         Content-Type: application/json\r\n\
         Content-Length: 4194304\r\n\
         \r\n"
    );
    let (status, _, _) =
        send_headers_only_expect_fast_response(addr, &req_bad_auth, fast_deadline).await;
    assert_eq!(status, 401);

    // 3. Invalid Host (even WITH valid Bearer) + 4 MiB Content-Length with NO body -> immediate 403.
    let req_bad_host = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: evil.example:{port}\r\n\
         Authorization: Bearer {valid_token}\r\n\
         Content-Type: application/json\r\n\
         Content-Length: 4194304\r\n\
         \r\n"
    );
    let (status, _, _) =
        send_headers_only_expect_fast_response(addr, &req_bad_host, fast_deadline).await;
    assert_eq!(status, 403);

    // 4. Invalid Origin (even WITH valid Host & Bearer) + 4 MiB Content-Length -> immediate 403.
    let req_bad_origin = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Origin: https://attacker.example\r\n\
         Authorization: Bearer {valid_token}\r\n\
         Content-Type: application/json\r\n\
         Content-Length: 4194304\r\n\
         \r\n"
    );
    let (status, _, _) =
        send_headers_only_expect_fast_response(addr, &req_bad_origin, fast_deadline).await;
    assert_eq!(status, 403);

    // 5. Public OAuth endpoints enforce strict 64 KiB body cap without reading/allocating 4 MiB.
    for path in ["/oauth/register", "/oauth/token", "/oauth/revoke"] {
        let req_public_oversize = format!(
            "POST {path} HTTP/1.1\r\n\
             Host: 127.0.0.1:{port}\r\n\
             Content-Type: application/json\r\n\
             Content-Length: 4194304\r\n\
             \r\n"
        );
        let (status, _, _) =
            send_headers_only_expect_fast_response(addr, &req_public_oversize, fast_deadline).await;
        assert_eq!(status, 413, "public endpoint {path} must reject >64 KiB");
    }

    // 6. CORS OPTIONS with oversize Content-Length -> immediate 413 without reading body.
    let req_options_oversize = format!(
        "OPTIONS /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Content-Length: 4194304\r\n\
         \r\n"
    );
    let (status, _, _) =
        send_headers_only_expect_fast_response(addr, &req_options_oversize, fast_deadline).await;
    assert_eq!(status, 413);

    // 7. Authenticated POST /mcp declaring >4 MiB -> immediate 413 without reading body.
    let req_auth_oversize = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Authorization: Bearer {valid_token}\r\n\
         Content-Type: application/json\r\n\
         Content-Length: 4194305\r\n\
         \r\n"
    );
    let (status, _, _) =
        send_headers_only_expect_fast_response(addr, &req_auth_oversize, fast_deadline).await;
    assert_eq!(status, 413);

    // 8. Small valid public OAuth register request still succeeds (201 Created).
    let dcr_body = r#"{"client_name":"TestClient","redirect_uris":["https://claude.ai/api/mcp/auth_callback"]}"#;
    let req_dcr_ok = format!(
        "POST /oauth/register HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Content-Type: application/json\r\n\
         Content-Length: {}\r\n\
         \r\n\
         {dcr_body}",
        dcr_body.len()
    );
    let (status, _, _) = send_raw_http(addr, &req_dcr_ok).await;
    assert_eq!(status, 201);

    handle.shutdown().await;
}

#[tokio::test]
async fn sec05_overload_503_is_offloaded_and_does_not_block_accept_loop() {
    use std::time::Duration;

    let backend = Arc::new(StubBackend::new());
    let server = Arc::new(McpServer::new(backend));
    let token_path = temp_token_path("sec05-overload-503");

    let handle = start_http_server(server, HttpServerConfig::new(0, &token_path))
        .await
        .unwrap();
    let addr = handle.local_addr();

    // Saturate all 64 concurrent connection permits with half-sent headers so handlers stay busy.
    let mut holders = Vec::with_capacity(64);
    for _ in 0..64 {
        let mut s = TcpStream::connect(addr).await.unwrap();
        s.write_all(b"POST /mcp HTTP/1.1\r\n").await.unwrap();
        s.flush().await.unwrap();
        holders.push(s);
    }

    // Give the accept loop a moment to dispatch all 64 connections and acquire every permit.
    tokio::time::sleep(Duration::from_millis(80)).await;

    // Open several silent slow clients at overload capacity that never read the 503 response.
    let mut silent_overload_clients = Vec::with_capacity(4);
    for _ in 0..4 {
        let s = TcpStream::connect(addr).await.unwrap();
        silent_overload_clients.push(s);
    }

    // Subsequent clients must STILL be accepted immediately and receive 503 Service Unavailable
    // without waiting for the silent clients above.
    for idx in 0..4 {
        let mut probe = tokio::time::timeout(Duration::from_millis(500), TcpStream::connect(addr))
            .await
            .unwrap_or_else(|_| panic!("accept loop blocked on probe {idx}"))
            .unwrap();
        let mut resp = Vec::new();
        tokio::time::timeout(Duration::from_millis(500), probe.read_to_end(&mut resp))
            .await
            .unwrap_or_else(|_| panic!("503 response stalled on probe {idx}"))
            .unwrap();
        let text = String::from_utf8(resp).unwrap();
        assert!(
            text.starts_with("HTTP/1.1 503 Service Unavailable\r\n"),
            "expected 503 on probe {idx}, got: {text}"
        );
    }

    drop(silent_overload_clients);
    drop(holders);
    handle.shutdown().await;
}

#[tokio::test]
async fn core_six_tools_expose_exact_mcp_2026_annotations_and_read_page_prompt_isolation() {
    use prism_mcp::UNTRUSTED_WEB_DATA_SECURITY_NOTICE;

    let backend = Arc::new(StubBackend::new());
    let server = McpServer::new(backend);

    let list_resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/list"
        }))
        .await
        .unwrap();
    let tools = list_resp.result.unwrap()["tools"]
        .as_array()
        .unwrap()
        .clone();
    assert_eq!(tools.len(), 6);

    let expected_annotations = [
        ("prism_list_targets", true, false, true, false),
        ("prism_read_page", true, false, true, true),
        ("prism_act", false, false, false, true),
        ("prism_sidepanel_control", false, false, false, true),
        ("prism_shields_control", false, false, true, false),
        ("prism_run_dsl", false, true, false, true),
    ];

    for (name, read_only, destructive, idempotent, open_world) in expected_annotations {
        let tool = tools
            .iter()
            .find(|t| t["name"] == name)
            .unwrap_or_else(|| panic!("missing core tool {name}"));
        let ann = tool["annotations"]
            .as_object()
            .unwrap_or_else(|| panic!("missing annotations on {name}"));
        assert_eq!(ann["readOnlyHint"], json!(read_only), "{name} readOnlyHint");
        assert_eq!(
            ann["destructiveHint"],
            json!(destructive),
            "{name} destructiveHint"
        );
        assert_eq!(
            ann["idempotentHint"],
            json!(idempotent),
            "{name} idempotentHint"
        );
        assert_eq!(
            ann["openWorldHint"],
            json!(open_world),
            "{name} openWorldHint"
        );
    }

    // Verify `prism_read_page` attaches Prompt Injection isolation fields to `structuredContent`
    // WITHOUT breaking the original `ReadPageOutput` JSON inside `content[0].text`.
    let read_resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": {
                "name": "prism_read_page",
                "arguments": { "target_id": "@active_tab", "mode": "reader" }
            }
        }))
        .await
        .unwrap();
    let res = read_resp.result.unwrap();
    assert_eq!(res["isError"], json!(false));
    assert_eq!(
        res["structuredContent"]["untrusted_web_content"],
        json!(true)
    );
    assert_eq!(
        res["structuredContent"]["security_notice"],
        json!(UNTRUSTED_WEB_DATA_SECURITY_NOTICE)
    );
    let raw_text_payload: ReadPageOutput =
        serde_json::from_str(res["content"][0]["text"].as_str().unwrap())
            .expect("content[0].text must remain backward-compatible ReadPageOutput JSON");
    assert_eq!(raw_text_payload.axtree_rev, 3);
    assert_eq!(raw_text_payload.target_id, "@active_tab");

    // Non-web-read tools like `prism_list_targets` must NOT carry untrusted_web_content.
    let list_call = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": { "name": "prism_list_targets", "arguments": {} }
        }))
        .await
        .unwrap();
    assert!(list_call.result.unwrap()["structuredContent"]
        .get("untrusted_web_content")
        .is_none());
}

#[tokio::test]
async fn cr02_mcp_server_blocks_enabling_sidepanel_ai_read_fail_closed() {
    let backend = Arc::new(StubBackend::new());
    let server = McpServer::new(backend.clone());

    // Attempting `toggle_ai_read(true)` via MCP MUST return ERR_SIDEPANEL_AI_DISABLED.
    let resp_toggle_true = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": {
                "name": "prism_sidepanel_control",
                "arguments": { "action": "toggle_ai_read", "ai_read_enabled": true }
            }
        }))
        .await
        .unwrap();
    let res = resp_toggle_true.result.unwrap();
    assert_eq!(res["isError"], json!(true));
    assert_eq!(
        res["structuredContent"]["error_code"],
        json!("ERR_SIDEPANEL_AI_DISABLED")
    );

    // Attempting `open` with `ai_read_enabled: true` MUST also be blocked fail-closed.
    let resp_open_true = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": {
                "name": "prism_sidepanel_control",
                "arguments": { "action": "open", "ai_read_enabled": true }
            }
        }))
        .await
        .unwrap();
    let res2 = resp_open_true.result.unwrap();
    assert_eq!(res2["isError"], json!(true));
    assert_eq!(
        res2["structuredContent"]["error_code"],
        json!("ERR_SIDEPANEL_AI_DISABLED")
    );

    // Privilege-downgrading `toggle_ai_read(false)` MUST still succeed.
    let resp_toggle_false = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": {
                "name": "prism_sidepanel_control",
                "arguments": { "action": "toggle_ai_read", "ai_read_enabled": false }
            }
        }))
        .await
        .unwrap();
    let res3 = resp_toggle_false.result.unwrap();
    assert_eq!(res3["isError"], json!(false));
    assert_eq!(res3["structuredContent"]["ai_read_enabled"], json!(false));
}

#[tokio::test]
async fn http_sliding_window_rate_limit_returns_429_with_retry_after_and_supports_unlimited_zero() {
    let backend = Arc::new(StubBackend::new());
    let server = Arc::new(McpServer::new(backend));
    let token_path = temp_token_path("http-rate-limit");

    let http_cfg = HttpServerConfig::new(0, &token_path).with_max_requests_per_minute(3);
    let handle = start_http_server(Arc::clone(&server), http_cfg)
        .await
        .unwrap();
    let addr = handle.local_addr();
    let port = addr.port();
    let tok = handle.token().as_str().to_owned();
    let ping_body = r#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#;

    // Unauthenticated 401 requests MUST NOT consume authenticated rate-limit quota.
    for _ in 0..5 {
        let req_unauth = format!(
            "POST /mcp HTTP/1.1\r\n\
             Host: 127.0.0.1:{port}\r\n\
             Content-Length: {}\r\n\
             \r\n\
             {ping_body}",
            ping_body.len()
        );
        let (status, _, _) = send_raw_http(addr, &req_unauth).await;
        assert_eq!(status, 401);
    }

    // First 3 authenticated requests succeed.
    for _ in 0..3 {
        let req = format!(
            "POST /mcp HTTP/1.1\r\n\
             Host: 127.0.0.1:{port}\r\n\
             Authorization: Bearer {tok}\r\n\
             Content-Length: {}\r\n\
             \r\n\
             {ping_body}",
            ping_body.len()
        );
        let (status, _, _) = send_raw_http(addr, &req).await;
        assert_eq!(status, 200);
    }

    // 4th authenticated request hits 429 Too Many Requests with Retry-After and JSON error payload.
    let req_4th = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Authorization: Bearer {tok}\r\n\
         Content-Length: {}\r\n\
         \r\n\
         {ping_body}",
        ping_body.len()
    );
    let (status, head, body) = send_raw_http(addr, &req_4th).await;
    assert_eq!(status, 429);
    assert!(
        head.lines()
            .any(|l| l.to_ascii_lowercase().starts_with("retry-after:")),
        "429 response must include Retry-After header, got: {head}"
    );
    let err_json: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(err_json["error"], json!("rate_limit_exceeded"));

    handle.shutdown().await;

    // `max_requests_per_minute = 0` disables rate limiting cleanly for load tests.
    let unlimited_token_path = temp_token_path("http-rate-unlimited");
    let unlimited_cfg =
        HttpServerConfig::new(0, &unlimited_token_path).with_max_requests_per_minute(0);
    let handle2 = start_http_server(server, unlimited_cfg).await.unwrap();
    let addr2 = handle2.local_addr();
    let port2 = addr2.port();
    let tok2 = handle2.token().as_str().to_owned();
    for _ in 0..6 {
        let req = format!(
            "POST /mcp HTTP/1.1\r\n\
             Host: 127.0.0.1:{port2}\r\n\
             Authorization: Bearer {tok2}\r\n\
             Content-Length: {}\r\n\
             \r\n\
             {ping_body}",
            ping_body.len()
        );
        let (status, _, _) = send_raw_http(addr2, &req).await;
        assert_eq!(status, 200);
    }
    handle2.shutdown().await;
}

#[tokio::test]
async fn http_run_dsl_emits_sse_progress_notifications_when_accept_event_stream_and_keeps_json_unchanged(
) {
    let backend = Arc::new(StubBackend::new());
    let server = Arc::new(McpServer::new(backend));
    let token_path = temp_token_path("http-dsl-sse");
    let handle = start_http_server(server, HttpServerConfig::new(0, &token_path))
        .await
        .unwrap();
    let addr = handle.local_addr();
    let port = addr.port();
    let tok = handle.token().as_str().to_owned();

    let dsl_req_body = serde_json::to_string(&json!({
        "jsonrpc": "2.0",
        "id": 501,
        "method": "tools/call",
        "params": {
            "name": "prism_run_dsl",
            "arguments": { "dsl_source": "read @active_tab mode=axtree;", "max_steps": 5 },
            "_meta": { "progressToken": "tok-dsl-progress-501" }
        }
    }))
    .unwrap();

    // 1. Accept: text/event-stream -> SSE with start progress, completion progress, and final JSON-RPC result.
    let sse_req = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Authorization: Bearer {tok}\r\n\
         Accept: text/event-stream\r\n\
         Content-Type: application/json\r\n\
         Content-Length: {}\r\n\
         \r\n\
         {dsl_req_body}",
        dsl_req_body.len()
    );
    let (status, head, body) = send_raw_http(addr, &sse_req).await;
    assert_eq!(status, 200);
    assert!(head.contains("Content-Type: text/event-stream"));

    let events: Vec<Value> = body
        .split("\n\n")
        .filter(|chunk| !chunk.trim().is_empty())
        .map(|chunk| {
            let data_line = chunk
                .lines()
                .find_map(|l| l.strip_prefix("data: "))
                .unwrap_or_else(|| panic!("missing SSE data line in frame: {chunk}"));
            serde_json::from_str::<Value>(data_line).unwrap()
        })
        .collect();
    assert_eq!(
        events.len(),
        3,
        "expected start progress, completion progress, and final result events; got: {events:?}"
    );
    assert_eq!(events[0]["method"], json!("notifications/progress"));
    assert_eq!(
        events[0]["params"]["progressToken"],
        json!("tok-dsl-progress-501")
    );
    assert_eq!(events[0]["params"]["progress"], json!(0));
    assert_eq!(events[0]["params"]["total"], json!(100));

    assert_eq!(events[1]["method"], json!("notifications/progress"));
    assert_eq!(
        events[1]["params"]["progressToken"],
        json!("tok-dsl-progress-501")
    );
    assert_eq!(events[1]["params"]["progress"], json!(100));
    assert_eq!(events[1]["params"]["total"], json!(100));

    assert_eq!(events[2]["id"], json!(501));
    assert_eq!(events[2]["result"]["isError"], json!(false));
    assert_eq!(
        events[2]["result"]["structuredContent"]["steps_executed"],
        json!(2)
    );

    // 2. Accept: application/json -> stays plain single JSON response with zero SSE framing.
    let json_req = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Authorization: Bearer {tok}\r\n\
         Accept: application/json\r\n\
         Content-Type: application/json\r\n\
         Content-Length: {}\r\n\
         \r\n\
         {dsl_req_body}",
        dsl_req_body.len()
    );
    let (status, head, body) = send_raw_http(addr, &json_req).await;
    assert_eq!(status, 200);
    assert!(head.contains("Content-Type: application/json"));
    let parsed: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(parsed["id"], json!(501));
    assert_eq!(parsed["result"]["isError"], json!(false));
    assert_eq!(
        parsed["result"]["structuredContent"]["steps_executed"],
        json!(2)
    );

    // 3. CR-09 integration check: Content-Length: +5 and chunk size +5 rejected with 400 Bad Request.
    let plus_cl_req = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Authorization: Bearer {tok}\r\n\
         Content-Length: +5\r\n\
         \r\n\
         hello"
    );
    let (status, _, _) = send_raw_http(addr, &plus_cl_req).await;
    assert_eq!(status, 400);

    let plus_chunk_req = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Authorization: Bearer {tok}\r\n\
         Transfer-Encoding: chunked\r\n\
         \r\n\
         +5\r\nhello\r\n0\r\n\r\n"
    );
    let (status, _, _) = send_raw_http(addr, &plus_chunk_req).await;
    assert_eq!(status, 400);

    handle.shutdown().await;
}

#[tokio::test]
async fn blk01_remote_oauth_with_loopback_host_header_marks_request_remote_and_forwards_remote_header(
) {
    use prism_mcp::{
        is_current_request_remote, pkce_s256_challenge, AuthenticatedSessionBridgeClient,
        HybridSessionBackend, McpServerConfig, OAuthScope, PrismExtensionBackend,
        RemoteMcpOAuthConfig, RemoteOAuthManager, SessionBridgeEndpoint,
    };
    use std::time::Duration;
    use tokio::net::TcpListener;

    #[derive(Debug, Clone)]
    struct BridgeCapture {
        path: String,
        source_header: Option<String>,
        body: Value,
    }

    let captures: Arc<Mutex<Vec<BridgeCapture>>> = Arc::new(Mutex::new(Vec::new()));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let bridge_addr = listener.local_addr().unwrap();
    let bridge_token = "blk01_bridge_token_0123456789abcdef";

    let captures_ref = Arc::clone(&captures);
    let mock_bridge = tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let cap_inner = Arc::clone(&captures_ref);
            let expected_auth = format!("Bearer {bridge_token}");
            tokio::spawn(async move {
                let (read_half, mut write_half) = stream.split();
                let mut reader = BufReader::new(read_half);
                let mut req_line = String::new();
                if reader.read_line(&mut req_line).await.unwrap_or(0) == 0 {
                    return;
                }
                let path = req_line.split_whitespace().nth(1).unwrap_or("").to_owned();
                let mut auth_ok = false;
                let mut content_len = 0usize;
                let mut source_header = None;
                loop {
                    let mut line = String::new();
                    if reader.read_line(&mut line).await.unwrap_or(0) == 0 || line.trim().is_empty()
                    {
                        break;
                    }
                    if let Some((k, v)) = line.split_once(':') {
                        if k.eq_ignore_ascii_case("authorization") && v.trim() == expected_auth {
                            auth_ok = true;
                        } else if k.eq_ignore_ascii_case("content-length") {
                            content_len = v.trim().parse().unwrap_or(0);
                        } else if k.eq_ignore_ascii_case("x-prism-request-source") {
                            source_header = Some(v.trim().to_owned());
                        }
                    }
                }
                let mut body = vec![0u8; content_len];
                if content_len > 0 {
                    let _ = reader.read_exact(&mut body).await;
                }
                let req_json: Value = serde_json::from_slice(&body).unwrap_or(json!({}));
                cap_inner.lock().unwrap().push(BridgeCapture {
                    path: path.clone(),
                    source_header,
                    body: req_json.clone(),
                });

                let (status, resp_body) = if !auth_ok {
                    (401u16, json!({ "error": "unauthorized" }))
                } else {
                    match path.as_str() {
                        "/bridge/v1/list_targets" => (
                            200,
                            json!({
                                "targets": [{
                                    "target_id": "tab-tunnel",
                                    "kind": "main_tab",
                                    "url": "https://ide.example.com",
                                    "title": "Tunnel IDE",
                                    "is_active": true,
                                    "is_zero_ai_blocked": false,
                                    "ai_read_enabled": true
                                }]
                            }),
                        ),
                        "/bridge/v1/editor_write" => (
                            200,
                            json!({
                                "target_id": req_json["target_id"],
                                "executed": true,
                                "mode": req_json["mode"],
                                "bytes_written": req_json["content"].as_str().unwrap_or("").len(),
                                "new_axtree_rev": 2,
                                "message": "ok"
                            }),
                        ),
                        _ => (404, json!({ "error": "not found" })),
                    }
                };
                let bytes = serde_json::to_vec(&resp_body).unwrap();
                let head = format!(
                    "HTTP/1.1 {status} OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    bytes.len()
                );
                let _ = write_half.write_all(head.as_bytes()).await;
                let _ = write_half.write_all(&bytes).await;
                let _ = write_half.flush().await;
            });
        }
    });

    struct TunnelObserverBackend {
        inner: Arc<HybridSessionBackend>,
        observed_remote: Arc<Mutex<Vec<bool>>>,
    }

    impl PrismBackend for TunnelObserverBackend {
        fn list_targets(&self) -> Result<ListTargetsOutput, McpBackendError> {
            self.observed_remote
                .lock()
                .unwrap()
                .push(is_current_request_remote());
            self.inner.list_targets()
        }
        fn read_page(&self, input: ReadPageInput) -> Result<ReadPageOutput, McpBackendError> {
            self.inner.read_page(input)
        }
        fn act(&self, input: ActInput) -> Result<ActOutput, McpBackendError> {
            self.inner.act(input)
        }
        fn sidepanel_control(
            &self,
            input: SidePanelControlInput,
        ) -> Result<SidePanelControlOutput, McpBackendError> {
            self.inner.sidepanel_control(input)
        }
        fn shields_control(
            &self,
            input: ShieldsControlInput,
        ) -> Result<ShieldsControlOutput, McpBackendError> {
            self.inner.shields_control(input)
        }
        fn run_dsl(&self, input: RunDslInput) -> Result<RunDslOutput, McpBackendError> {
            self.inner.run_dsl(input)
        }
    }

    let endpoint = SessionBridgeEndpoint::new(
        &format!("http://127.0.0.1:{}", bridge_addr.port()),
        bridge_token,
    )
    .unwrap();
    let bridge_client = AuthenticatedSessionBridgeClient::from_endpoint(endpoint)
        .with_timeouts(Duration::from_secs(2), Duration::from_secs(2));
    let fallback = Arc::new(StubBackend::new());
    let hybrid = Arc::new(HybridSessionBackend::new(bridge_client, fallback, None));
    let observed_remote = Arc::new(Mutex::new(Vec::new()));
    let observer = Arc::new(TunnelObserverBackend {
        inner: Arc::clone(&hybrid),
        observed_remote: Arc::clone(&observed_remote),
    });

    let server = Arc::new(
        McpServer::with_config(observer, McpServerConfig::with_extensions())
            .with_extension_backend(Arc::clone(&hybrid) as Arc<dyn PrismExtensionBackend>),
    );

    let oauth_cfg = RemoteMcpOAuthConfig::new("tunnel.prism.example.com").unwrap();
    let oauth_mgr = Arc::new(RemoteOAuthManager::new(oauth_cfg));
    let reg = oauth_mgr
        .register_client(
            "Cloudflare Tunnel Client",
            vec!["https://claude.ai/api/mcp/auth_callback".to_owned()],
        )
        .unwrap();
    let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
    let challenge = pkce_s256_challenge(verifier);
    let pending = oauth_mgr
        .create_pending_authorization(
            &reg.client_id,
            "https://claude.ai/api/mcp/auth_callback",
            "prism:read prism:act",
            &challenge,
            "S256",
            None,
        )
        .unwrap();
    let (auth_code, _, _) = oauth_mgr
        .approve_authorization(
            &pending.request_id,
            vec![OAuthScope::PrismRead, OAuthScope::PrismAct],
        )
        .unwrap();
    let oauth_access_token = oauth_mgr
        .exchange_code_for_token(
            &reg.client_id,
            &auth_code,
            "https://claude.ai/api/mcp/auth_callback",
            verifier,
        )
        .unwrap()
        .access_token;

    let token_path = temp_token_path("blk01-tunnel-host");
    let mut http_cfg = HttpServerConfig::new(0, &token_path);
    http_cfg.remote_oauth = Some(oauth_mgr);
    let handle = start_http_server(server, http_cfg).await.unwrap();
    let addr = handle.local_addr();
    let port = addr.port();
    let local_bearer = handle.token().as_str().to_owned();

    // 1. Simulate Cloudflare Tunnel (`--http-host-header localhost:<port>`) carrying a Remote OAuth 2.1 token.
    let editor_body = serde_json::to_string(&json!({
        "jsonrpc": "2.0",
        "id": 701,
        "method": "tools/call",
        "params": {
            "name": "prism_editor_write",
            "arguments": {
                "target_id": "tab-tunnel",
                "axtree_rev": 1,
                "content": "pub const VIA_TUNNEL: bool = true;",
                "mode": "replace_all"
            }
        }
    }))
    .unwrap();
    let tunnel_req = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: localhost:{port}\r\n\
         Authorization: Bearer {oauth_access_token}\r\n\
         Content-Type: application/json\r\n\
         Content-Length: {}\r\n\
         \r\n\
         {editor_body}",
        editor_body.len()
    );
    let (status, _, body) = send_raw_http(addr, &tunnel_req).await;
    assert_eq!(status, 200, "unexpected status {status}: {body}");
    let parsed: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(parsed["result"]["isError"], json!(false));

    // Must observe `is_current_request_remote() == true` despite `Host: localhost:<port>`!
    assert_eq!(
        observed_remote.lock().unwrap().last().copied(),
        Some(true),
        "OAuth 2.1 remote request with rewritten Host: localhost:<port> MUST set is_current_request_remote() == true"
    );

    // 2. Contrast with local 0600 bearer token on `Host: localhost:<port>` -> MUST stay local (`false`).
    let local_editor_body = serde_json::to_string(&json!({
        "jsonrpc": "2.0",
        "id": 702,
        "method": "tools/call",
        "params": {
            "name": "prism_editor_write",
            "arguments": {
                "target_id": "tab-tunnel",
                "axtree_rev": 2,
                "content": "pub const LOCAL: bool = true;",
                "mode": "insert_at_cursor"
            }
        }
    }))
    .unwrap();
    let local_req = format!(
        "POST /mcp HTTP/1.1\r\n\
         Host: localhost:{port}\r\n\
         Authorization: Bearer {local_bearer}\r\n\
         Content-Type: application/json\r\n\
         Content-Length: {}\r\n\
         \r\n\
         {local_editor_body}",
        local_editor_body.len()
    );
    let (status, _, body) = send_raw_http(addr, &local_req).await;
    assert_eq!(status, 200, "unexpected status {status}: {body}");
    assert_eq!(
        observed_remote.lock().unwrap().last().copied(),
        Some(false),
        "local 0600 bearer request on localhost:<port> must remain local"
    );

    // Inspect recorded Session Bridge headers and payloads.
    let cap_snapshot = captures.lock().unwrap().clone();
    let tunnel_ed = cap_snapshot
        .iter()
        .find(|c| c.path == "/bridge/v1/editor_write" && c.body["mode"] == "replace_all")
        .expect("tunnel editor_write captured");
    assert_eq!(tunnel_ed.source_header.as_deref(), Some("remote"));
    assert_eq!(tunnel_ed.body["is_remote_mcp"], json!(true));

    let local_ed = cap_snapshot
        .iter()
        .find(|c| c.path == "/bridge/v1/editor_write" && c.body["mode"] == "insert_at_cursor")
        .expect("local editor_write captured");
    assert_eq!(local_ed.source_header.as_deref(), Some("local"));
    assert_eq!(local_ed.body["is_remote_mcp"], json!(false));

    mock_bridge.abort();
    handle.shutdown().await;
}

async fn send_raw_http_bytes(
    addr: std::net::SocketAddr,
    raw_request: &str,
) -> (u16, String, Vec<u8>) {
    let mut stream = TcpStream::connect(addr).await.unwrap();
    stream.write_all(raw_request.as_bytes()).await.unwrap();
    stream.flush().await.unwrap();

    let mut raw_resp = Vec::new();
    stream.read_to_end(&mut raw_resp).await.unwrap();
    let split_pos = raw_resp
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .expect("HTTP response must contain CRLFCRLF header terminator");
    let head = String::from_utf8(raw_resp[..split_pos].to_vec()).unwrap();
    let body = raw_resp[split_pos + 4..].to_vec();
    let status_line = head.lines().next().unwrap();
    let status: u16 = status_line
        .split_whitespace()
        .nth(1)
        .unwrap()
        .parse()
        .unwrap();
    (status, head, body)
}

#[tokio::test]
async fn initialize_advertises_server_info_title_and_icons_for_local_and_remote_modes() {
    use prism_mcp::{PRISM_ICON_DATA_URI, PRISM_ICON_DATA_URI_SIZE};

    // 1. Default local mode (no public_icon_url): advertises embedded Data URI icon.
    let local_server = McpServer::new(Arc::new(StubBackend::new()));
    assert_eq!(local_server.public_icon_url(), None);

    let local_init = local_server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 801,
            "method": "initialize",
            "params": { "protocolVersion": "2025-03-26" }
        }))
        .await
        .expect("initialize response");
    assert!(local_init.error.is_none());

    let local_info = &local_init.result.unwrap()["serverInfo"];
    assert_eq!(local_info["name"], json!("prism-mcp"));
    assert_eq!(local_info["title"], json!("Project Prism Browser"));
    let local_icons = local_info["icons"]
        .as_array()
        .expect("serverInfo.icons must be an array");
    assert_eq!(local_icons.len(), 1);
    assert_eq!(local_icons[0]["src"], json!(PRISM_ICON_DATA_URI));
    assert_eq!(local_icons[0]["mimeType"], json!("image/png"));
    assert_eq!(local_icons[0]["sizes"], json!([PRISM_ICON_DATA_URI_SIZE]));

    // 2. Remote mode with public_icon_url: public 128x128 PNG + same-host 32x32 ICO + embedded fallback.
    let remote_icon = "https://prism-mcp-relay.example.workers.dev/icon.png";
    let remote_server =
        McpServer::new(Arc::new(StubBackend::new())).with_public_icon_url(remote_icon);
    assert_eq!(remote_server.public_icon_url(), Some(remote_icon));

    let remote_init = remote_server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 802,
            "method": "initialize",
            "params": { "protocolVersion": "2025-03-26" }
        }))
        .await
        .expect("initialize response");
    assert!(remote_init.error.is_none());

    let remote_info = &remote_init.result.unwrap()["serverInfo"];
    assert_eq!(remote_info["title"], json!("Project Prism Browser"));
    let remote_icons = remote_info["icons"]
        .as_array()
        .expect("remote serverInfo.icons must be an array");
    assert_eq!(remote_icons.len(), 3);
    assert_eq!(remote_icons[0]["src"], json!(remote_icon));
    assert_eq!(remote_icons[0]["mimeType"], json!("image/png"));
    assert_eq!(remote_icons[0]["sizes"], json!(["128x128"]));

    assert_eq!(
        remote_icons[1]["src"],
        json!("https://prism-mcp-relay.example.workers.dev/favicon.ico")
    );
    assert_eq!(remote_icons[1]["mimeType"], json!("image/x-icon"));
    assert_eq!(remote_icons[1]["sizes"], json!(["32x32"]));

    assert_eq!(remote_icons[2]["src"], json!(PRISM_ICON_DATA_URI));
    assert_eq!(remote_icons[2]["mimeType"], json!("image/png"));
    assert_eq!(remote_icons[2]["sizes"], json!([PRISM_ICON_DATA_URI_SIZE]));
}

#[tokio::test]
async fn http_serves_unauthenticated_static_icons_and_oauth_consent_page_logo() {
    use prism_mcp::{
        pkce_s256_challenge, RemoteMcpOAuthConfig, RemoteOAuthManager, PRISM_FAVICON_ICO_BYTES,
        PRISM_ICON_DATA_URI, PRISM_ICON_PNG_BYTES,
    };

    let public_host = "relay.prism.example.com";
    let oauth_cfg = RemoteMcpOAuthConfig::new(public_host).unwrap();
    let oauth_mgr = Arc::new(RemoteOAuthManager::new(oauth_cfg));
    let reg = oauth_mgr
        .register_client(
            "Claude Desktop Test",
            vec!["https://claude.ai/api/mcp/auth_callback".to_owned()],
        )
        .unwrap();

    let server = Arc::new(
        McpServer::new(Arc::new(StubBackend::new()))
            .with_public_icon_url(format!("https://{public_host}/icon.png")),
    );
    let token_path = temp_token_path("icons-oauth-logo");
    let mut http_cfg = HttpServerConfig::new(0, &token_path);
    http_cfg.remote_oauth = Some(oauth_mgr);
    let handle = start_http_server(server, http_cfg).await.unwrap();
    let addr = handle.local_addr();
    let port = addr.port();

    // 1. GET /icon.png without Authorization header succeeds with valid PNG magic bytes.
    let (status, head, body) = send_raw_http_bytes(
        addr,
        &format!("GET /icon.png HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n"),
    )
    .await;
    assert_eq!(status, 200);
    assert!(head.contains("Content-Type: image/png"));
    assert!(head.contains("Cache-Control: public, max-age=86400"));
    assert!(!head.contains("Cache-Control: no-store"));
    assert!(head.contains("Access-Control-Allow-Origin: *"));
    assert!(head.contains("X-Content-Type-Options: nosniff"));
    assert_eq!(&body[..8], b"\x89PNG\r\n\x1a\n");
    assert_eq!(body.as_slice(), PRISM_ICON_PNG_BYTES);

    // 2. HEAD /icon.png via allowed public tunnel host returns Content-Length with empty body.
    let (status, head, body) = send_raw_http_bytes(
        addr,
        &format!("HEAD /icon.png HTTP/1.1\r\nHost: {public_host}\r\n\r\n"),
    )
    .await;
    assert_eq!(status, 200);
    assert!(head.contains(&format!("Content-Length: {}", PRISM_ICON_PNG_BYTES.len())));
    assert!(body.is_empty());

    // 3. GET /favicon.ico without Authorization header returns valid 32x32 ICO bytes.
    let (status, head, body) = send_raw_http_bytes(
        addr,
        &format!("GET /favicon.ico HTTP/1.1\r\nHost: {public_host}\r\n\r\n"),
    )
    .await;
    assert_eq!(status, 200);
    assert!(head.contains("Content-Type: image/x-icon"));
    assert!(head.contains("Cache-Control: public, max-age=86400"));
    assert_eq!(
        &body[..14],
        &[0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x20, 0x20, 0x00, 0x00, 0x01, 0x00, 0x20, 0x00]
    );
    assert_eq!(body.as_slice(), PRISM_FAVICON_ICO_BYTES);

    // 4. DNS Rebinding defense still blocks foreign Host on static icon endpoints.
    let (status, _, _) = send_raw_http_bytes(
        addr,
        "GET /icon.png HTTP/1.1\r\nHost: evil.attacker.example\r\n\r\n",
    )
    .await;
    assert_eq!(status, 403);

    // 5. OAuth consent HTML page includes favicon links and embedded 44x44 Prism browser logo.
    let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
    let challenge = pkce_s256_challenge(verifier);
    let authorize_req = format!(
        "GET /oauth/authorize?client_id={}&redirect_uri=https%3A%2F%2Fclaude.ai%2Fapi%2Fmcp%2Fauth_callback&scope=prism%3Aread&code_challenge={challenge}&code_challenge_method=S256 HTTP/1.1\r\n\
         Host: {public_host}\r\n\
         Accept: text/html\r\n\
         \r\n",
        reg.client_id
    );
    let (status, head, html) = send_raw_http(addr, &authorize_req).await;
    assert_eq!(status, 200);
    assert!(head.contains("Content-Type: text/html; charset=utf-8"));
    assert!(html.contains(r#"<link rel="icon" type="image/png" href="/icon.png" />"#));
    assert!(html.contains(r#"<link rel="shortcut icon" href="/favicon.ico" />"#));
    assert!(html.contains(PRISM_ICON_DATA_URI));
    assert!(html.contains(r#"width="44" height="44""#));

    handle.shutdown().await;
}
