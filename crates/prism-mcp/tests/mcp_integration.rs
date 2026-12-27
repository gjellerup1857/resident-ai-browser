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
