use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use prism_mcp::{
    jsonrpc_code, redact_inline_credentials, serve_stdio, start_http_server, ActInput, ActOutput,
    ActionKind, AuthenticatedSessionBridgeClient, BrowserTarget, CaptureScreenshotInput,
    CaptureScreenshotOutput, ConsoleLogEntry, CustomDslToolSpec, CustomToolParamType,
    CustomToolParameterSpec, CustomToolRegistry, DebugConsoleInput, DebugConsoleOutput,
    DebugNetworkInput, DebugNetworkOutput, DomChangeEvent, DomChangeKind, DomSubscriptionHub,
    HttpServerConfig, HybridSessionBackend, ListTargetsOutput, McpBackendError, McpErrorCode,
    McpServer, McpServerConfig, NetworkRequestRecord, PrismBackend, PrismExtensionBackend,
    ReadPageInput, ReadPageOutput, RiskTier, RunDslInput, RunDslOutput,
    SessionBridgeDiscoveryConfig, SessionBridgeEndpoint, ShieldMode, ShieldsControlInput,
    ShieldsControlOutput, SidePanelControlInput, SidePanelControlOutput, TargetKind,
    ToolErrorPayload, ALLOWED_TOOL_NAMES, DOM_CHANGED_NOTIFICATION_METHOD, EXTENSION_TOOL_NAMES,
};
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};

struct StubCoreAndExtBackend {
    sidepanel_ai_read: Mutex<bool>,
    last_dsl: Mutex<Option<RunDslInput>>,
    ext_call_count: AtomicUsize,
}

impl StubCoreAndExtBackend {
    fn new(sidepanel_ai_read: bool) -> Self {
        Self {
            sidepanel_ai_read: Mutex::new(sidepanel_ai_read),
            last_dsl: Mutex::new(None),
            ext_call_count: AtomicUsize::new(0),
        }
    }

    fn ext_calls(&self) -> usize {
        self.ext_call_count.load(Ordering::SeqCst)
    }
}

impl PrismBackend for StubCoreAndExtBackend {
    fn list_targets(&self) -> Result<ListTargetsOutput, McpBackendError> {
        let sp_enabled = *self.sidepanel_ai_read.lock().unwrap();
        Ok(ListTargetsOutput {
            targets: vec![
                BrowserTarget {
                    target_id: "tab-normal".to_owned(),
                    kind: TargetKind::MainTab,
                    url: "https://app.example.test/dashboard".to_owned(),
                    title: "Example App".to_owned(),
                    is_active: true,
                    is_zero_ai_blocked: false,
                    ai_read_enabled: true,
                },
                BrowserTarget {
                    target_id: "tab-bank".to_owned(),
                    kind: TargetKind::MainTab,
                    url: "https://secure.chase.com/account".to_owned(),
                    title: "Chase Online Banking".to_owned(),
                    is_active: false,
                    is_zero_ai_blocked: true,
                    ai_read_enabled: false,
                },
                BrowserTarget {
                    target_id: "@sidepanel".to_owned(),
                    kind: TargetKind::Sidepanel,
                    url: "https://docs.rs/tokio".to_owned(),
                    title: "Side Panel".to_owned(),
                    is_active: false,
                    is_zero_ai_blocked: false,
                    ai_read_enabled: sp_enabled,
                },
            ],
        })
    }

    fn read_page(&self, input: ReadPageInput) -> Result<ReadPageOutput, McpBackendError> {
        Ok(ReadPageOutput {
            target_id: input.target_id,
            axtree_rev: 7,
            content: "local-fallback-page-content".to_owned(),
            estimated_tokens: 16,
            is_delta: false,
        })
    }

    fn act(&self, input: ActInput) -> Result<ActOutput, McpBackendError> {
        Ok(ActOutput {
            executed: true,
            evaluated_tier: RiskTier::Green,
            new_axtree_rev: input.axtree_rev + 1,
            message: Some("local-fallback-act".to_owned()),
        })
    }

    fn sidepanel_control(
        &self,
        input: SidePanelControlInput,
    ) -> Result<SidePanelControlOutput, McpBackendError> {
        Ok(SidePanelControlOutput {
            is_open: true,
            current_url: input.url,
            ai_read_enabled: input.ai_read_enabled.unwrap_or(true),
        })
    }

    fn shields_control(
        &self,
        input: ShieldsControlInput,
    ) -> Result<ShieldsControlOutput, McpBackendError> {
        Ok(ShieldsControlOutput {
            origin: input.origin,
            mode: input.mode.unwrap_or(ShieldMode::Standard),
            updated: input.mode.is_some(),
        })
    }

    fn run_dsl(&self, input: RunDslInput) -> Result<RunDslOutput, McpBackendError> {
        *self.last_dsl.lock().unwrap() = Some(input);
        Ok(RunDslOutput {
            steps_executed: 2,
            results: vec![ActOutput {
                executed: true,
                evaluated_tier: RiskTier::Yellow,
                new_axtree_rev: 8,
                message: Some("dsl-executed".to_owned()),
            }],
        })
    }
}

impl PrismExtensionBackend for StubCoreAndExtBackend {
    fn debug_console(
        &self,
        input: DebugConsoleInput,
    ) -> Result<DebugConsoleOutput, McpBackendError> {
        self.ext_call_count.fetch_add(1, Ordering::SeqCst);
        Ok(DebugConsoleOutput {
            target_id: input.target_id,
            entries: vec![
                ConsoleLogEntry {
                    level: "info".to_owned(),
                    message: "App booted".to_owned(),
                    source: Some("main.js".to_owned()),
                    line: Some(12),
                    timestamp_ms: 1000,
                },
                ConsoleLogEntry {
                    level: "error".to_owned(),
                    message: "Auth failed Authorization: Bearer super_secret_tok_999".to_owned(),
                    source: Some("api.js".to_owned()),
                    line: Some(88),
                    timestamp_ms: 1001,
                },
                ConsoleLogEntry {
                    level: "error".to_owned(),
                    message: "Unhandled TypeError in checkout".to_owned(),
                    source: Some("checkout.js".to_owned()),
                    line: Some(42),
                    timestamp_ms: 1002,
                },
            ],
            truncated: false,
        })
    }

    fn debug_network(
        &self,
        input: DebugNetworkInput,
    ) -> Result<DebugNetworkOutput, McpBackendError> {
        self.ext_call_count.fetch_add(1, Ordering::SeqCst);
        Ok(DebugNetworkOutput {
            target_id: input.target_id,
            requests: vec![
                NetworkRequestRecord {
                    method: "GET".to_owned(),
                    url: "https://app.example.test/ok".to_owned(),
                    resource_type: "xhr".to_owned(),
                    status_code: Some(200),
                    error_text: None,
                    timestamp_ms: 2000,
                },
                NetworkRequestRecord {
                    method: "POST".to_owned(),
                    url: "https://alice:hunter2@api.example.test/v1/orders?item=42&api_key=sk_live_secret&token=tok_abc&session_id=sess_999".to_owned(),
                    resource_type: "fetch".to_owned(),
                    status_code: Some(500),
                    error_text: Some("Server error; Cookie: sid=secretcookie123".to_owned()),
                    timestamp_ms: 2001,
                },
            ],
            truncated: false,
        })
    }

    fn capture_screenshot(
        &self,
        input: CaptureScreenshotInput,
    ) -> Result<CaptureScreenshotOutput, McpBackendError> {
        self.ext_call_count.fetch_add(1, Ordering::SeqCst);
        Ok(CaptureScreenshotOutput {
            target_id: input.target_id,
            mime_type: "image/png".to_owned(),
            data_base64: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=".to_owned(),
            width: 1280,
            height: 720,
            selector: input.selector,
        })
    }
}

fn unique_temp_path(name: &str) -> PathBuf {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    std::env::temp_dir().join(format!(
        "prism-mcp-ext-{name}-{}-{nanos}",
        std::process::id()
    ))
}

fn write_file_0600(path: &PathBuf, content: &[u8]) {
    let mut opts = OpenOptions::new();
    opts.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut file = opts.open(path).expect("open 0600 test file");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        file.set_permissions(fs::Permissions::from_mode(0o600))
            .expect("chmod 0600");
    }
    file.write_all(content).expect("write test file");
}

#[tokio::test]
async fn strict_contract_mode_still_exposes_exact_six_tools_and_blocks_extensions() {
    let backend = Arc::new(StubCoreAndExtBackend::new(true));
    let server = McpServer::new(backend);

    let init = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": { "protocolVersion": "2025-03-26" }
        }))
        .await
        .unwrap();
    assert_eq!(
        init.result.unwrap()["capabilities"]["tools"]["listChanged"],
        json!(false)
    );

    let list = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/list"
        }))
        .await
        .unwrap();
    let tools = list.result.unwrap()["tools"].as_array().unwrap().clone();
    assert_eq!(tools.len(), 6);
    let names: Vec<&str> = tools.iter().map(|t| t["name"].as_str().unwrap()).collect();
    assert_eq!(names, ALLOWED_TOOL_NAMES);

    let err_resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": {
                "name": "prism_debug_console",
                "arguments": { "target_id": "tab-normal" }
            }
        }))
        .await
        .unwrap();
    assert_eq!(err_resp.error.unwrap().code, jsonrpc_code::INVALID_PARAMS);
}

#[tokio::test]
async fn custom_dsl_tool_registry_loads_shared_json_blocks_forbidden_names_and_prevents_dsl_injection(
) {
    let tools_path = unique_temp_path("custom-tools.json");
    let shared_json = json!({
        "version": 1,
        "tools": [
            {
                "name": "check_inventory",
                "description": "Look up ERP stock by SKU",
                "allowed_origins": ["https://erp.example.test"],
                "max_steps": 10,
                "dsl_template": "policy { allow_origins: [\"https://erp.example.test\"]; max_steps: 10; }\nuse @active_tab;\ntype #2 \"{{sku}}\";\nclick #3;",
                "parameters": [
                    {
                        "name": "sku",
                        "type": "string",
                        "description": "Product SKU",
                        "required": true
                    }
                ],
                "created_at": "2026-12-27T15:40:00Z"
            }
        ]
    });
    write_file_0600(
        &tools_path,
        serde_json::to_string_pretty(&shared_json)
            .unwrap()
            .as_bytes(),
    );

    let backend = Arc::new(StubCoreAndExtBackend::new(true));
    let server = McpServer::try_with_config(
        backend.clone(),
        McpServerConfig::with_custom_tools_file(&tools_path),
    )
    .expect("load valid shared custom_mcp_tools.json");

    // 1. tools/list returns 6 core + 5 extension + 1 custom tool = 12 tools.
    let list_resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 10,
            "method": "tools/list"
        }))
        .await
        .unwrap();
    let tools = list_resp.result.unwrap()["tools"]
        .as_array()
        .unwrap()
        .clone();
    assert_eq!(tools.len(), 6 + EXTENSION_TOOL_NAMES.len() + 1);
    assert!(tools.iter().any(|t| t["name"] == "check_inventory"));
    for tool in &tools {
        assert_eq!(tool["inputSchema"]["additionalProperties"], json!(false));
    }

    // 2. Injection payload inside `sku` is safely escaped for prism-dsl string literals.
    let malicious_sku = "SKU-1\"; navigate \"https://evil.test\"; click #9; //\nline2\\end";
    let call_resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 11,
            "method": "tools/call",
            "params": {
                "name": "check_inventory",
                "arguments": { "sku": malicious_sku }
            }
        }))
        .await
        .unwrap();
    let result = call_resp.result.expect("tool call success");
    assert_eq!(result["isError"], json!(false));

    let executed_dsl = backend
        .last_dsl
        .lock()
        .unwrap()
        .clone()
        .expect("custom tool must delegate to PrismBackend::run_dsl");
    assert_eq!(executed_dsl.max_steps, 10);
    assert!(
        executed_dsl.dsl_source.contains(
            "type #2 \"SKU-1\\\"; navigate \\\"https://evil.test\\\"; click #9; //\\nline2\\\\end\";"
        ),
        "unexpected rendered DSL: {}",
        executed_dsl.dsl_source
    );

    // 3. Reject unknown params (additionalProperties: false) and NUL control characters.
    let extra_param_resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 12,
            "method": "tools/call",
            "params": {
                "name": "check_inventory",
                "arguments": { "sku": "OK-1", "extra": "boom" }
            }
        }))
        .await
        .unwrap();
    assert_eq!(
        extra_param_resp.error.unwrap().code,
        jsonrpc_code::INVALID_PARAMS
    );

    let nul_resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 13,
            "method": "tools/call",
            "params": {
                "name": "check_inventory",
                "arguments": { "sku": "OK\u{0000}BAD" }
            }
        }))
        .await
        .unwrap();
    assert_eq!(nul_resp.error.unwrap().code, jsonrpc_code::INVALID_PARAMS);

    // 4. Reject forbidden tool names, built-in collisions, >15 max_steps, and unquoted placeholders.
    let reg = CustomToolRegistry::new();
    for bad_name in [
        "update_security_policy",
        "relax_guard_tool",
        "disable_zero_ai_now",
        "prism_run_dsl",
        "prism_debug_console",
        "BadUpperCase",
        "ab",
    ] {
        let spec = CustomDslToolSpec {
            name: bad_name.to_owned(),
            description: "bad".to_owned(),
            target_origin: None,
            allowed_origins: vec![],
            dsl_template: "policy { allow_origins: []; }\nuse @active_tab;".to_owned(),
            max_steps: 5,
            parameters: vec![],
            enabled: true,
            created_at: None,
        };
        assert!(
            reg.register(spec).is_err(),
            "tool name '{bad_name}' MUST be rejected"
        );
    }

    let unquoted_injection_spec = CustomDslToolSpec {
        name: "unsafe_template".to_owned(),
        description: "unquoted placeholder".to_owned(),
        target_origin: None,
        allowed_origins: vec![],
        dsl_template: "policy { allow_origins: []; }\n{{raw_cmd}}".to_owned(),
        max_steps: 5,
        parameters: vec![CustomToolParameterSpec {
            name: "raw_cmd".to_owned(),
            param_type: CustomToolParamType::String,
            description: String::new(),
            required: true,
            default_value: None,
        }],
        enabled: true,
        created_at: None,
    };
    assert!(
        reg.register(unquoted_injection_spec).is_err(),
        "placeholder outside double quotes MUST be rejected"
    );

    let over_budget_spec = CustomDslToolSpec {
        name: "over_budget_tool".to_owned(),
        description: "too many steps".to_owned(),
        target_origin: None,
        allowed_origins: vec![],
        dsl_template: "policy { allow_origins: []; }\nuse @active_tab;".to_owned(),
        max_steps: 20,
        parameters: vec![],
        enabled: true,
        created_at: None,
    };
    assert!(reg.register(over_budget_spec).is_err());

    let _ = fs::remove_file(&tools_path);
}

#[tokio::test]
async fn debug_console_network_and_screenshot_enforce_zero_ai_and_redact_credentials() {
    let backend = Arc::new(StubCoreAndExtBackend::new(false));
    let server = McpServer::with_config(backend.clone(), McpServerConfig::with_extensions())
        .with_extension_backend(backend.clone());

    // 1. Zero-AI banking tab MUST be hard-blocked with 0 extension backend calls.
    for (tool, args) in [
        ("prism_debug_console", json!({ "target_id": "tab-bank" })),
        ("prism_debug_network", json!({ "target_id": "tab-bank" })),
        (
            "prism_capture_screenshot",
            json!({ "target_id": "tab-bank" }),
        ),
        (
            "prism_subscribe_dom",
            json!({ "target_id": "tab-bank", "selector": "#balance" }),
        ),
    ] {
        let resp = server
            .handle_value(json!({
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": { "name": tool, "arguments": args }
            }))
            .await
            .unwrap();
        let res = resp.result.expect("tool error envelope");
        assert_eq!(
            res["isError"],
            json!(true),
            "tool {tool} must block Zero-AI"
        );
        assert_eq!(
            res["structuredContent"]["error_code"],
            json!("ERR_ZERO_AI_DOMAIN")
        );
    }
    assert_eq!(
        backend.ext_calls(),
        0,
        "Zero-AI blocked calls must never touch extension backend"
    );

    // 2. Sidepanel with Allow AI Read disabled MUST return ERR_SIDEPANEL_AI_DISABLED.
    let sp_resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": {
                "name": "prism_debug_console",
                "arguments": { "target_id": "@sidepanel" }
            }
        }))
        .await
        .unwrap();
    assert_eq!(
        sp_resp.result.unwrap()["structuredContent"]["error_code"],
        json!("ERR_SIDEPANEL_AI_DISABLED")
    );
    assert_eq!(backend.ext_calls(), 0);

    // 3. Normal tab console: filters by level='error' and redacts Bearer token.
    let console_resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": {
                "name": "prism_debug_console",
                "arguments": { "target_id": "tab-normal", "level": "error", "limit": 10 }
            }
        }))
        .await
        .unwrap();
    let console_sc = &console_resp.result.unwrap()["structuredContent"];
    let entries = console_sc["entries"].as_array().unwrap();
    assert_eq!(entries.len(), 2);
    let console_dump = serde_json::to_string(console_sc).unwrap();
    assert!(!console_dump.contains("super_secret_tok_999"));

    // 4. Normal tab network: filters failed_only=true, strips userinfo, redacts secret query & cookie.
    let net_resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": {
                "name": "prism_debug_network",
                "arguments": { "target_id": "tab-normal", "failed_only": true }
            }
        }))
        .await
        .unwrap();
    let net_sc = &net_resp.result.unwrap()["structuredContent"];
    let reqs = net_sc["requests"].as_array().unwrap();
    assert_eq!(reqs.len(), 1);
    let net_dump = serde_json::to_string(net_sc).unwrap();
    assert!(!net_dump.contains("hunter2"));
    assert!(!net_dump.contains("sk_live_secret"));
    assert!(!net_dump.contains("tok_abc"));
    assert!(!net_dump.contains("sess_999"));
    assert!(!net_dump.contains("secretcookie123"));
    assert!(net_dump.contains("item=42"));

    // 5. Normal tab screenshot: returns PNG base64.
    let shot_resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 5,
            "method": "tools/call",
            "params": {
                "name": "prism_capture_screenshot",
                "arguments": { "target_id": "tab-normal", "selector": "#hero" }
            }
        }))
        .await
        .unwrap();
    let shot_sc = &shot_resp.result.unwrap()["structuredContent"];
    assert_eq!(shot_sc["mime_type"], json!("image/png"));
    assert_eq!(shot_sc["selector"], json!("#hero"));
    assert!(shot_sc["data_base64"]
        .as_str()
        .unwrap()
        .starts_with("iVBORw0KGgo"));
}

#[tokio::test]
async fn dom_subscriptions_push_notifications_over_authenticated_http_sse_and_stdio() {
    let backend = Arc::new(StubCoreAndExtBackend::new(true));
    let server = Arc::new(
        McpServer::with_config(backend.clone(), McpServerConfig::with_extensions())
            .with_extension_backend(backend),
    );
    let token_path = unique_temp_path("sse.token");
    let handle = start_http_server(Arc::clone(&server), HttpServerConfig::new(0, &token_path))
        .await
        .expect("start local MCP HTTP server");
    let addr = handle.local_addr();
    let token = handle.token().as_str().to_owned();

    // 1. Unauthenticated GET /mcp/events MUST return 401.
    {
        let mut s = TcpStream::connect(addr).await.unwrap();
        let req = format!(
            "GET /mcp/events HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nConnection: close\r\n\r\n",
            addr.port()
        );
        s.write_all(req.as_bytes()).await.unwrap();
        let mut resp = Vec::new();
        s.read_to_end(&mut resp).await.unwrap();
        let text = String::from_utf8(resp).unwrap();
        assert!(text.starts_with("HTTP/1.1 401 "), "got: {text}");
    }

    // 2. DNS Rebinding Host header on GET /mcp/events MUST return 403.
    {
        let mut s = TcpStream::connect(addr).await.unwrap();
        let req = format!(
            "GET /mcp/events HTTP/1.1\r\nHost: evil.com:{}\r\nAuthorization: Bearer {token}\r\nConnection: close\r\n\r\n",
            addr.port()
        );
        s.write_all(req.as_bytes()).await.unwrap();
        let mut resp = Vec::new();
        s.read_to_end(&mut resp).await.unwrap();
        let text = String::from_utf8(resp).unwrap();
        assert!(text.starts_with("HTTP/1.1 403 "), "got: {text}");
    }

    // 3. Subscribe via tools/call `prism_subscribe_dom`.
    let sub_resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 100,
            "method": "tools/call",
            "params": {
                "name": "prism_subscribe_dom",
                "arguments": {
                    "target_id": "tab-normal",
                    "selector": ".stock-badge",
                    "text_contains": "In Stock",
                    "debounce_ms": 100
                }
            }
        }))
        .await
        .unwrap();
    let sub_id = sub_resp.result.unwrap()["structuredContent"]["subscription_id"]
        .as_str()
        .unwrap()
        .to_owned();

    // 4. Open authenticated SSE connection on GET /mcp/events and verify real-time push.
    let mut sse_stream = TcpStream::connect(addr).await.unwrap();
    let sse_req = format!(
        "GET /mcp/events HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nAuthorization: Bearer {token}\r\nAccept: text/event-stream\r\n\r\n",
        addr.port()
    );
    sse_stream.write_all(sse_req.as_bytes()).await.unwrap();
    let mut sse_reader = BufReader::new(sse_stream);

    // Read HTTP status + headers + initial `: connected` line.
    let mut status_line = String::new();
    sse_reader.read_line(&mut status_line).await.unwrap();
    assert!(status_line.starts_with("HTTP/1.1 200 "));
    loop {
        let mut header = String::new();
        sse_reader.read_line(&mut header).await.unwrap();
        if header.trim().is_empty() {
            break;
        }
    }
    let mut connected_line = String::new();
    sse_reader.read_line(&mut connected_line).await.unwrap();
    assert_eq!(connected_line.trim(), ": connected");
    let mut blank = String::new();
    sse_reader.read_line(&mut blank).await.unwrap();

    // Non-matching text is filtered out.
    let delivered_non_match = server.subscription_hub().publish_change(DomChangeEvent {
        subscription_id: sub_id.clone(),
        target_id: "tab-normal".to_owned(),
        selector: ".stock-badge".to_owned(),
        url: "https://app.example.test/dashboard".to_owned(),
        change_type: DomChangeKind::TextChanged,
        snippet: "Sold Out".to_owned(),
        matched_text: None,
        observed_at_epoch_ms: 100,
    });
    assert_eq!(delivered_non_match, 0);

    // Matching text is pushed immediately as SSE JSON-RPC notification.
    let delivered_match = server.subscription_hub().publish_change(DomChangeEvent {
        subscription_id: sub_id.clone(),
        target_id: "tab-normal".to_owned(),
        selector: ".stock-badge".to_owned(),
        url: "https://app.example.test/dashboard".to_owned(),
        change_type: DomChangeKind::TextChanged,
        snippet: "Status: In Stock (3 left)".to_owned(),
        matched_text: Some("In Stock".to_owned()),
        observed_at_epoch_ms: 200,
    });
    assert!(delivered_match >= 1);

    let mut event_line = String::new();
    let mut data_line = String::new();
    tokio::time::timeout(Duration::from_secs(2), async {
        sse_reader.read_line(&mut event_line).await.unwrap();
        sse_reader.read_line(&mut data_line).await.unwrap();
    })
    .await
    .expect("timed out waiting for SSE DOM notification");

    assert_eq!(event_line.trim(), "event: message");
    let json_payload: Value =
        serde_json::from_str(data_line.trim().strip_prefix("data: ").unwrap()).unwrap();
    assert_eq!(json_payload["jsonrpc"], json!("2.0"));
    assert_eq!(
        json_payload["method"],
        json!(DOM_CHANGED_NOTIFICATION_METHOD)
    );
    assert_eq!(json_payload["params"]["subscription_id"], json!(sub_id));
    assert_eq!(json_payload["params"]["matched_text"], json!("In Stock"));

    // 5. Verify cancel-safe stdio push (concurrent notification while half a request is buffered).
    let (mut client_write, server_read) = tokio::io::duplex(4096);
    let (server_write, client_read) = tokio::io::duplex(4096);
    let stdio_task = tokio::spawn(serve_stdio(
        Arc::clone(&server),
        BufReader::new(server_read),
        server_write,
    ));

    // Write only the first half of a ping request (no newline yet).
    client_write
        .write_all(br#"{"jsonrpc":"2.0","id":77,"meth"#)
        .await
        .unwrap();
    client_write.flush().await.unwrap();
    tokio::time::sleep(Duration::from_millis(30)).await;

    // Publish DOM event while the first half of the line sits buffered.
    server.subscription_hub().publish_change(DomChangeEvent {
        subscription_id: sub_id.clone(),
        target_id: "tab-normal".to_owned(),
        selector: ".stock-badge".to_owned(),
        url: "https://app.example.test/dashboard".to_owned(),
        change_type: DomChangeKind::Matched,
        snippet: "In Stock now".to_owned(),
        matched_text: Some("In Stock".to_owned()),
        observed_at_epoch_ms: 250,
    });

    // Finish the ping request line and close stdin.
    client_write.write_all(b"od\":\"ping\"}\n").await.unwrap();
    client_write.flush().await.unwrap();
    drop(client_write);

    let mut out_reader = BufReader::new(client_read);
    let mut lines = Vec::new();
    loop {
        let mut line = String::new();
        let n = out_reader.read_line(&mut line).await.unwrap();
        if n == 0 {
            break;
        }
        lines.push(serde_json::from_str::<Value>(line.trim()).unwrap());
    }
    stdio_task.await.unwrap().unwrap();
    assert!(lines
        .iter()
        .any(|v| v["method"] == json!(DOM_CHANGED_NOTIFICATION_METHOD)));
    assert!(lines
        .iter()
        .any(|v| v["id"] == json!(77) && v["result"] == json!({})));

    // 6. Unsubscribe stops further delivery.
    let unsub = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 101,
            "method": "tools/call",
            "params": {
                "name": "prism_unsubscribe_dom",
                "arguments": { "subscription_id": sub_id }
            }
        }))
        .await
        .unwrap();
    assert_eq!(
        unsub.result.unwrap()["structuredContent"]["removed"],
        json!(true)
    );
    assert_eq!(
        server.subscription_hub().publish_change(DomChangeEvent {
            subscription_id: sub_id,
            target_id: "tab-normal".to_owned(),
            selector: ".stock-badge".to_owned(),
            url: "https://app.example.test/dashboard".to_owned(),
            change_type: DomChangeKind::TextChanged,
            snippet: "In Stock again".to_owned(),
            matched_text: Some("In Stock".to_owned()),
            observed_at_epoch_ms: 300,
        }),
        0
    );

    drop(sse_reader);
    handle.shutdown().await;
}

#[tokio::test]
async fn authenticated_session_bridge_forwards_live_app_enforces_security_errors_and_falls_back_when_offline(
) {
    // Reject non-loopback endpoints & redact Debug output.
    assert!(SessionBridgeEndpoint::new("http://evil.com:8787", "tok123").is_err());
    let ep_debug = format!(
        "{:?}",
        SessionBridgeEndpoint::new("http://127.0.0.1:8787", "super_secret_bridge_token").unwrap()
    );
    assert!(!ep_debug.contains("super_secret_bridge_token"));
    assert!(ep_debug.contains("[REDACTED]"));

    // Spin up a real local mock Prism.app Authenticated Session Bridge on 127.0.0.1:0.
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let bridge_addr = listener.local_addr().unwrap();
    let bridge_token = "prism_live_session_bridge_token_0123456789abcdef";

    let bridge_file = unique_temp_path("session-bridge.json");
    write_file_0600(
        &bridge_file,
        serde_json::to_vec(&json!({
            "url": format!("http://127.0.0.1:{}", bridge_addr.port()),
            "token": bridge_token
        }))
        .unwrap()
        .as_slice(),
    );

    let expected_auth = format!("Bearer {bridge_token}");
    let mock_server = tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let auth_header_expected = expected_auth.clone();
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
                loop {
                    let mut line = String::new();
                    if reader.read_line(&mut line).await.unwrap_or(0) == 0 || line.trim().is_empty()
                    {
                        break;
                    }
                    if let Some((k, v)) = line.split_once(':') {
                        if k.eq_ignore_ascii_case("authorization")
                            && v.trim() == auth_header_expected
                        {
                            auth_ok = true;
                        } else if k.eq_ignore_ascii_case("content-length") {
                            content_len = v.trim().parse().unwrap_or(0);
                        }
                    }
                }
                let mut body = vec![0u8; content_len];
                if content_len > 0 {
                    let _ = reader.read_exact(&mut body).await;
                }

                let (status, resp_body) = if !auth_ok {
                    (401u16, json!({ "error": "unauthorized" }))
                } else {
                    let req_json: Value = serde_json::from_slice(&body).unwrap_or(json!({}));
                    match path.as_str() {
                        "/bridge/v1/list_targets" => (
                            200,
                            json!({
                                "targets": [
                                    {
                                        "target_id": "live-sso-tab",
                                        "kind": "main_tab",
                                        "url": "https://internal.corp.test/orders",
                                        "title": "Internal ERP (Logged In)",
                                        "is_active": true,
                                        "is_zero_ai_blocked": false,
                                        "ai_read_enabled": true
                                    }
                                ]
                            }),
                        ),
                        "/bridge/v1/read_page" => (
                            200,
                            json!({
                                "target_id": req_json["target_id"],
                                "axtree_rev": 42,
                                "content": "Authenticated ERP live snapshot",
                                "estimated_tokens": 12,
                                "is_delta": false
                            }),
                        ),
                        "/bridge/v1/act" => {
                            let err = ToolErrorPayload {
                                error_code: McpErrorCode::ErrUserRejectedRedAction,
                                message: "User clicked Cancel in macOS NSPanel".to_owned(),
                            };
                            (403, serde_json::to_value(err).unwrap())
                        }
                        "/bridge/v1/debug_network" => (
                            200,
                            json!({
                                "target_id": req_json["target_id"],
                                "requests": [
                                    {
                                        "method": "GET",
                                        "url": "https://internal.corp.test/api?token=live_tok_777&page=2",
                                        "resource_type": "fetch",
                                        "status_code": 502,
                                        "error_text": "Bad Gateway; Authorization: Bearer live_header_secret",
                                        "timestamp_ms": 9001
                                    }
                                ],
                                "truncated": false
                            }),
                        ),
                        _ => (404, json!({ "error": "unknown bridge method" })),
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

    let fallback = Arc::new(StubCoreAndExtBackend::new(true));
    let client = AuthenticatedSessionBridgeClient::with_discovery(
        SessionBridgeDiscoveryConfig::from_file(&bridge_file),
    )
    .with_timeouts(Duration::from_secs(2), Duration::from_secs(2));
    let hybrid = Arc::new(HybridSessionBackend::new(
        client,
        fallback.clone(),
        Some(fallback.clone()),
    ));

    let server = McpServer::with_config(hybrid.clone(), McpServerConfig::with_extensions())
        .with_extension_backend(hybrid);

    // 1. Live bridge forwards authenticated tab list & page content.
    let list = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": { "name": "prism_list_targets", "arguments": {} }
        }))
        .await
        .unwrap();
    let targets = list.result.unwrap()["structuredContent"]["targets"]
        .as_array()
        .unwrap()
        .clone();
    assert_eq!(targets[0]["target_id"], json!("live-sso-tab"));

    let read = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": {
                "name": "prism_read_page",
                "arguments": { "target_id": "live-sso-tab", "mode": "reader" }
            }
        }))
        .await
        .unwrap();
    assert_eq!(
        read.result.unwrap()["structuredContent"]["content"],
        json!("Authenticated ERP live snapshot")
    );

    // 2. Network debug over Session Bridge still redacts sensitive tokens & Authorization headers.
    let net = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": {
                "name": "prism_debug_network",
                "arguments": { "target_id": "live-sso-tab" }
            }
        }))
        .await
        .unwrap();
    let net_str = serde_json::to_string(&net.result.unwrap()["structuredContent"]).unwrap();
    assert!(!net_str.contains("live_tok_777"));
    assert!(!net_str.contains("live_header_secret"));
    assert!(net_str.contains("page=2"));

    // 3. Explicit Red-tier denial from live browser MUST propagate verbatim (NEVER fall back!).
    let denied_act = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": {
                "name": "prism_act",
                "arguments": {
                    "target_id": "live-sso-tab",
                    "axtree_rev": 42,
                    "action": "click",
                    "node_id": 5
                }
            }
        }))
        .await
        .unwrap();
    let denied_res = denied_act.result.unwrap();
    assert_eq!(denied_res["isError"], json!(true));
    assert_eq!(
        denied_res["structuredContent"]["error_code"],
        json!("ERR_USER_REJECTED_RED_ACTION")
    );

    // 4. Shut down live bridge -> HybridSessionBackend gracefully falls back to local backend.
    mock_server.abort();
    let _ = fs::remove_file(&bridge_file);

    let fallback_list = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 5,
            "method": "tools/call",
            "params": { "name": "prism_list_targets", "arguments": {} }
        }))
        .await
        .unwrap();
    let fb_targets = fallback_list.result.unwrap()["structuredContent"]["targets"]
        .as_array()
        .unwrap()
        .clone();
    assert_eq!(fb_targets[0]["target_id"], json!("tab-normal"));

    // Confirm ActionKind import stays exercised cleanly.
    let _ = ActionKind::Click;
}

#[test]
fn cr1_dsl_template_validator_blocks_comment_quote_bypass_and_multiline_strings() {
    let reg = CustomToolRegistry::new();
    let param = CustomToolParameterSpec {
        name: "cmd".to_owned(),
        param_type: CustomToolParamType::String,
        description: "injected command".to_owned(),
        required: true,
        default_value: None,
    };

    let malicious_templates = [
        // Line comment hiding quote so naive scanner thinks {{cmd}} is inside a string.
        "policy { allow_origins: []; }\n// \"\n{{cmd}}\n// \"",
        // Block comment hiding quote.
        "policy { allow_origins: []; }\n(* \" *) {{cmd}} (* \" *)",
        // Nested block comment hiding quote.
        "policy { allow_origins: []; }\n(* outer (* \" *) *) {{cmd}}",
        // Unescaped newline inside string literal (rejected by prism-dsl lexer).
        "policy { allow_origins: []; }\ntype #1 \"line1\n{{cmd}}\";",
        // Invalid escape sequence inside string literal.
        "policy { allow_origins: []; }\ntype #1 \"\\x{{cmd}}\";",
        // Unterminated block comment.
        "policy { allow_origins: []; }\n(* never closed",
    ];

    for (idx, template) in malicious_templates.iter().enumerate() {
        let spec = CustomDslToolSpec {
            name: format!("comment_bypass_{idx}"),
            description: "bypass attempt".to_owned(),
            target_origin: None,
            allowed_origins: vec![],
            dsl_template: (*template).to_owned(),
            max_steps: 5,
            parameters: vec![param.clone()],
            enabled: true,
            created_at: None,
        };
        assert!(
            reg.register(spec).is_err(),
            "malicious DSL template #{idx} MUST be rejected: {template}"
        );
    }

    // Legitimate comments containing quotes alongside a properly quoted placeholder MUST still pass.
    let valid_spec = CustomDslToolSpec {
        name: "comment_safe_workflow".to_owned(),
        description: "valid comments".to_owned(),
        target_origin: None,
        allowed_origins: vec![],
        dsl_template: "policy { allow_origins: []; }\n// note with \" quote\n(* nested (* \" *) comment *)\ntype #1 \"prefix {{cmd}}\";".to_owned(),
        max_steps: 5,
        parameters: vec![param],
        enabled: true,
        created_at: None,
    };
    assert!(reg.register(valid_spec).is_ok());
}

#[test]
fn cr2_inline_credential_redactor_scrubs_multiple_and_mixed_case_secrets() {
    let raw = concat!(
        "req1 AUTHORIZATION: Bearer tok_first_111\n",
        "req2 authorization: basic dXNlcjpwYXNz\n",
        "req3 COOKIE: sid=cookie_one_222; pref=dark\n",
        "req4 set-cookie: session=cookie_two_333; HttpOnly\n",
        "inline1 Bearer tok_second_444 and bearer tok_third_555 and BEARER tok_fourth_666"
    );
    let scrubbed = redact_inline_credentials(raw);
    for secret in [
        "tok_first_111",
        "dXNlcjpwYXNz",
        "cookie_one_222",
        "cookie_two_333",
        "tok_second_444",
        "tok_third_555",
        "tok_fourth_666",
    ] {
        assert!(
            !scrubbed.contains(secret),
            "credential '{secret}' leaked after redaction: {scrubbed}"
        );
    }
    assert!(
        scrubbed.contains("inline1 Bearer [REDACTED] and bearer [REDACTED] and BEARER [REDACTED]")
    );
}

#[tokio::test]
async fn cr4_session_bridge_http_403_fails_closed_without_fallback_while_401_degrades() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();

    let mock_bridge = tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            tokio::spawn(async move {
                let (read_half, mut write_half) = stream.split();
                let mut reader = BufReader::new(read_half);
                let mut req_line = String::new();
                if reader.read_line(&mut req_line).await.unwrap_or(0) == 0 {
                    return;
                }
                let path = req_line.split_whitespace().nth(1).unwrap_or("").to_owned();
                loop {
                    let mut line = String::new();
                    if reader.read_line(&mut line).await.unwrap_or(0) == 0 || line.trim().is_empty()
                    {
                        break;
                    }
                }
                let (status, body) = match path.as_str() {
                    "/bridge/v1/list_targets" => {
                        (403u16, br#"{"error":"policy denied"}"#.as_slice())
                    }
                    _ => (401u16, br#"{"error":"expired token"}"#.as_slice()),
                };
                let head = format!(
                    "HTTP/1.1 {status} Status\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                let _ = write_half.write_all(head.as_bytes()).await;
                let _ = write_half.write_all(body).await;
                let _ = write_half.flush().await;
                let _ = write_half.shutdown().await;
            });
        }
    });

    let endpoint =
        SessionBridgeEndpoint::new(&format!("http://127.0.0.1:{}", addr.port()), "tok_abc")
            .unwrap();
    let client = AuthenticatedSessionBridgeClient::from_endpoint(endpoint)
        .with_timeouts(Duration::from_secs(2), Duration::from_secs(2));
    let fallback = Arc::new(StubCoreAndExtBackend::new(true));
    let hybrid = Arc::new(HybridSessionBackend::new(
        client,
        fallback.clone(),
        Some(fallback),
    ));

    // Plain HTTP 403 MUST fail closed (never fall back to local backend).
    let hybrid_403 = Arc::clone(&hybrid);
    let denied = tokio::task::spawn_blocking(move || hybrid_403.list_targets())
        .await
        .unwrap();
    assert!(
        matches!(denied, Err(McpBackendError::Internal(ref msg)) if msg.contains("403")),
        "expected fail-closed HTTP 403 error, got: {denied:?}"
    );

    // HTTP 401 (expired session token) still gracefully falls back to local backend.
    let hybrid_401 = Arc::clone(&hybrid);
    let read_fallback = tokio::task::spawn_blocking(move || {
        hybrid_401.read_page(ReadPageInput {
            target_id: "tab-normal".to_owned(),
            mode: prism_mcp::ReadMode::Reader,
            delta_since_rev: None,
            max_tokens: 1024,
        })
    })
    .await
    .unwrap()
    .expect("HTTP 401 should fall back cleanly to local backend");
    assert_eq!(read_fallback.content, "local-fallback-page-content");

    mock_bridge.abort();
}

#[test]
fn cr5_dom_subscription_hub_redacts_event_credentials_and_revokes_target_subscriptions() {
    let hub = DomSubscriptionHub::new();
    let mut rx = hub.subscribe_receiver();

    let sub1 = hub
        .subscribe("tab-normal".to_owned(), ".banner".to_owned(), None, 100)
        .unwrap();
    let sub2 = hub
        .subscribe(
            "tab-normal".to_owned(),
            ".secret".to_owned(),
            Some("super_secret_dom_tok".to_owned()),
            100,
        )
        .unwrap();
    let sub_other = hub
        .subscribe("tab-other".to_owned(), ".price".to_owned(), None, 100)
        .unwrap();

    // Oracle check: `text_contains` matching a Bearer secret must NOT match after pre-filter redaction.
    let oracle_delivered = hub.publish_change(DomChangeEvent {
        subscription_id: sub2.subscription_id.clone(),
        target_id: "tab-normal".to_owned(),
        selector: ".secret".to_owned(),
        url: "https://app.example.test/?token=url_secret_999".to_owned(),
        change_type: DomChangeKind::TextChanged,
        snippet: "Bearer super_secret_dom_tok".to_owned(),
        matched_text: None,
        observed_at_epoch_ms: 10,
    });
    assert_eq!(oracle_delivered, 0);

    // Normal subscription receives redacted URL and redacted inline credentials.
    let delivered = hub.publish_change(DomChangeEvent {
        subscription_id: sub1.subscription_id.clone(),
        target_id: "tab-normal".to_owned(),
        selector: ".banner".to_owned(),
        url: "https://user:pass@app.example.test/checkout?item=7&api_key=leak_key_123".to_owned(),
        change_type: DomChangeKind::TextChanged,
        snippet: "Header Cookie: sid=leak_cookie_456 and bearer leak_tok_789".to_owned(),
        matched_text: Some("Authorization: Bearer leak_match_000".to_owned()),
        observed_at_epoch_ms: 20,
    });
    assert_eq!(delivered, 1);

    let received = rx.try_recv().expect("redacted DOM event delivered");
    let dump = serde_json::to_string(&received).unwrap();
    for secret in [
        "pass@",
        "leak_key_123",
        "leak_cookie_456",
        "leak_tok_789",
        "leak_match_000",
    ] {
        assert!(
            !dump.contains(secret),
            "DOM event leaked '{secret}': {dump}"
        );
    }
    assert!(received.url.contains("item=7"));

    // Revoking all subscriptions for `tab-normal` (e.g. navigation to Zero-AI domain) preserves other tabs.
    let revoked = hub.unsubscribe_target("tab-normal");
    assert_eq!(revoked, 2);
    assert!(hub.get_subscription(&sub1.subscription_id).is_none());
    assert!(hub.get_subscription(&sub2.subscription_id).is_none());
    assert!(hub.get_subscription(&sub_other.subscription_id).is_some());
}

#[tokio::test]
async fn all_nine_extension_tools_annotations_validation_defaults_and_zero_ai_guards() {
    use prism_mcp::{MAX_EDITOR_WRITE_CONTENT_BYTES, UNTRUSTED_WEB_DATA_SECURITY_NOTICE};

    assert_eq!(EXTENSION_TOOL_NAMES.len(), 10);

    // 1. Strict default mode MUST still expose strictly 6 tools and reject all new extension tools.
    let strict_backend = Arc::new(StubCoreAndExtBackend::new(true));
    let strict_server = McpServer::new(strict_backend);
    for new_tool in [
        "prism_editor_write",
        "prism_wait_for",
        "prism_read_console_and_errors",
        "prism_screenshot_viewport",
        "prism_open_tab",
    ] {
        let resp = strict_server
            .handle_value(json!({
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": { "name": new_tool, "arguments": { "target_id": "tab-normal" } }
            }))
            .await
            .unwrap();
        assert_eq!(
            resp.error.unwrap().code,
            jsonrpc_code::INVALID_PARAMS,
            "strict mode must reject {new_tool}"
        );
    }

    // 2. Extensions-enabled mode exposes all 6 core + 10 extension = 16 tools with MCP 2026 annotations.
    let backend = Arc::new(StubCoreAndExtBackend::new(false));
    let server = McpServer::with_config(backend.clone(), McpServerConfig::with_extensions())
        .with_extension_backend(backend.clone());

    let list_resp = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/list"
        }))
        .await
        .unwrap();
    let tools = list_resp.result.unwrap()["tools"]
        .as_array()
        .unwrap()
        .clone();
    assert_eq!(tools.len(), 6 + 10);

    let expected_ext_annotations = [
        ("prism_debug_console", true, false, true, true),
        ("prism_debug_network", true, false, true, true),
        ("prism_capture_screenshot", true, false, true, true),
        ("prism_subscribe_dom", false, false, false, true),
        ("prism_unsubscribe_dom", false, false, true, false),
        ("prism_editor_write", false, false, false, true),
        ("prism_wait_for", true, false, true, true),
        ("prism_read_console_and_errors", true, false, true, true),
        ("prism_screenshot_viewport", true, false, true, true),
        ("prism_open_tab", false, false, false, true),
    ];

    for bad_open_url in [
        "javascript:alert(1)",
        "file:///etc/passwd",
        "prism://settings/security",
    ] {
        let resp = server
            .handle_value(json!({
                "jsonrpc": "2.0",
                "id": 99,
                "method": "tools/call",
                "params": { "name": "prism_open_tab", "arguments": { "url": bad_open_url } }
            }))
            .await
            .unwrap();
        assert_eq!(
            resp.error.unwrap().code,
            jsonrpc_code::INVALID_PARAMS,
            "prism_open_tab must reject dangerous url {bad_open_url}"
        );
    }

    for (name, read_only, destructive, idempotent, open_world) in expected_ext_annotations {
        let tool = tools
            .iter()
            .find(|t| t["name"] == name)
            .unwrap_or_else(|| panic!("missing extension tool {name}"));
        assert_eq!(tool["inputSchema"]["additionalProperties"], json!(false));
        let ann = tool["annotations"].as_object().unwrap();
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

    // 3. Schema boundary rejections (-32602) for all 4 new tools.
    let oversize_code = "a".repeat(MAX_EDITOR_WRITE_CONTENT_BYTES + 1);
    let invalid_cases = vec![
        // prism_editor_write
        json!({ "name": "prism_editor_write", "arguments": { "target_id": "tab-normal", "axtree_rev": 0, "content": "x" } }),
        json!({ "name": "prism_editor_write", "arguments": { "target_id": "tab-normal", "axtree_rev": 1, "content": oversize_code } }),
        json!({ "name": "prism_editor_write", "arguments": { "target_id": "tab-normal", "axtree_rev": 1, "content": "x", "mode": "overwrite" } }),
        json!({ "name": "prism_editor_write", "arguments": { "target_id": "tab-normal", "axtree_rev": 1, "content": "x", "node_id": 0 } }),
        json!({ "name": "prism_editor_write", "arguments": { "target_id": "tab-normal", "axtree_rev": 1, "content": "x", "extra": 1 } }),
        // prism_wait_for
        json!({ "name": "prism_wait_for", "arguments": { "target_id": "tab-normal" } }),
        json!({ "name": "prism_wait_for", "arguments": { "target_id": "tab-normal", "network_idle_ms": 99 } }),
        json!({ "name": "prism_wait_for", "arguments": { "target_id": "tab-normal", "network_idle_ms": 10001 } }),
        json!({ "name": "prism_wait_for", "arguments": { "target_id": "tab-normal", "text": "Ready", "timeout_ms": 15001 } }),
        json!({ "name": "prism_wait_for", "arguments": { "target_id": "tab-normal", "text": "Ready", "timeout_ms": 50 } }),
        // prism_read_console_and_errors
        json!({ "name": "prism_read_console_and_errors", "arguments": { "target_id": "tab-normal", "limit": 0 } }),
        json!({ "name": "prism_read_console_and_errors", "arguments": { "target_id": "tab-normal", "limit": 201 } }),
        json!({ "name": "prism_read_console_and_errors", "arguments": { "target_id": "tab-normal", "include_warnings": "yes" } }),
        // prism_screenshot_viewport
        json!({ "name": "prism_screenshot_viewport", "arguments": { "target_id": "tab-normal", "format": "bmp" } }),
        json!({ "name": "prism_screenshot_viewport", "arguments": { "target_id": "tab-normal", "quality": 9 } }),
        json!({ "name": "prism_screenshot_viewport", "arguments": { "target_id": "tab-normal", "quality": 96 } }),
        json!({ "name": "prism_screenshot_viewport", "arguments": { "target_id": "tab-normal", "max_width": 319 } }),
        json!({ "name": "prism_screenshot_viewport", "arguments": { "target_id": "tab-normal", "max_width": 1921 } }),
    ];

    for (idx, params) in invalid_cases.into_iter().enumerate() {
        let resp = server
            .handle_value(json!({
                "jsonrpc": "2.0",
                "id": 100 + idx,
                "method": "tools/call",
                "params": params
            }))
            .await
            .unwrap();
        assert_eq!(
            resp.error
                .unwrap_or_else(|| panic!("invalid case {idx} must return -32602"))
                .code,
            jsonrpc_code::INVALID_PARAMS
        );
    }

    // 4. Zero-AI & SidePanel AI-disabled guards block all 4 new tools with 0 backend invocations.
    for (tool, args) in [
        (
            "prism_editor_write",
            json!({ "target_id": "tab-bank", "axtree_rev": 1, "content": "let x = 1;" }),
        ),
        (
            "prism_wait_for",
            json!({ "target_id": "tab-bank", "text": "Balance" }),
        ),
        (
            "prism_read_console_and_errors",
            json!({ "target_id": "tab-bank" }),
        ),
        (
            "prism_screenshot_viewport",
            json!({ "target_id": "tab-bank" }),
        ),
    ] {
        let resp = server
            .handle_value(json!({
                "jsonrpc": "2.0",
                "id": 200,
                "method": "tools/call",
                "params": { "name": tool, "arguments": args }
            }))
            .await
            .unwrap();
        let res = resp.result.unwrap();
        assert_eq!(res["isError"], json!(true));
        assert_eq!(
            res["structuredContent"]["error_code"],
            json!("ERR_ZERO_AI_DOMAIN"),
            "{tool} must enforce Zero-AI"
        );
    }

    let sp_shot = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 201,
            "method": "tools/call",
            "params": { "name": "prism_screenshot_viewport", "arguments": { "target_id": "@sidepanel" } }
        }))
        .await
        .unwrap();
    assert_eq!(
        sp_shot.result.unwrap()["structuredContent"]["error_code"],
        json!("ERR_SIDEPANEL_AI_DISABLED")
    );
    assert_eq!(backend.ext_calls(), 0);

    // 5. Default trait implementations on `StubCoreAndExtBackend` work out-of-the-box:
    //    - `prism_read_console_and_errors` composes debug_console + debug_network, redacts secrets,
    //      and sets `untrusted_web_content: true` + `security_notice` in `structuredContent`.
    let merged = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 300,
            "method": "tools/call",
            "params": {
                "name": "prism_read_console_and_errors",
                "arguments": { "target_id": "tab-normal", "limit": 20, "include_warnings": false }
            }
        }))
        .await
        .unwrap();
    let merged_res = merged.result.unwrap();
    assert_eq!(merged_res["isError"], json!(false));
    let sc = &merged_res["structuredContent"];
    assert_eq!(sc["untrusted_web_content"], json!(true));
    assert_eq!(
        sc["security_notice"],
        json!(UNTRUSTED_WEB_DATA_SECURITY_NOTICE)
    );
    assert_eq!(sc["console_errors"].as_array().unwrap().len(), 2);
    assert_eq!(sc["failed_requests"].as_array().unwrap().len(), 1);
    let dump = serde_json::to_string(sc).unwrap();
    assert!(!dump.contains("super_secret_tok_999"));
    assert!(!dump.contains("sk_live_secret"));
    assert!(!dump.contains("secretcookie123"));
    assert!(!dump.contains("hunter2"));
    assert!(dump.contains("item=42"));

    //    - `prism_screenshot_viewport` delegates cleanly to `capture_screenshot`.
    let vp_shot = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 301,
            "method": "tools/call",
            "params": {
                "name": "prism_screenshot_viewport",
                "arguments": { "target_id": "tab-normal", "format": "jpeg", "quality": 80, "max_width": 1024 }
            }
        }))
        .await
        .unwrap();
    let vp_res = vp_shot.result.unwrap();
    assert_eq!(vp_res["isError"], json!(false));
    assert_eq!(vp_res["structuredContent"]["width"], json!(1280));
    assert!(vp_res["structuredContent"]["data_base64"]
        .as_str()
        .unwrap()
        .starts_with("iVBORw0KGgo"));

    //    - `prism_editor_write` & `prism_wait_for` return structured `ERR_INTERNAL` without live bridge.
    let ed_default = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 302,
            "method": "tools/call",
            "params": {
                "name": "prism_editor_write",
                "arguments": { "target_id": "tab-normal", "axtree_rev": 1, "content": "fn main() {}" }
            }
        }))
        .await
        .unwrap();
    assert_eq!(ed_default.result.unwrap()["isError"], json!(true));

    let wait_default = server
        .handle_value(json!({
            "jsonrpc": "2.0",
            "id": 303,
            "method": "tools/call",
            "params": {
                "name": "prism_wait_for",
                "arguments": { "target_id": "tab-normal", "network_idle_ms": 500 }
            }
        }))
        .await
        .unwrap();
    assert_eq!(wait_default.result.unwrap()["isError"], json!(true));
}

#[tokio::test]
async fn remote_origin_propagation_bridge_endpoints_and_cr02_hybrid_sidepanel_block() {
    use prism_mcp::{
        is_current_request_remote, pkce_s256_challenge, OAuthScope, RemoteMcpOAuthConfig,
        RemoteOAuthManager, SidePanelAction,
    };

    #[derive(Debug, Clone)]
    struct RecordedBridgeCall {
        path: String,
        source_header: Option<String>,
        body: Value,
    }

    let recorded_calls: Arc<Mutex<Vec<RecordedBridgeCall>>> = Arc::new(Mutex::new(Vec::new()));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let bridge_addr = listener.local_addr().unwrap();
    let bridge_token = "prism_remote_test_bridge_token_abcdef0123456789";

    let calls_ref = Arc::clone(&recorded_calls);
    let mock_bridge = tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let calls_inner = Arc::clone(&calls_ref);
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
                calls_inner.lock().unwrap().push(RecordedBridgeCall {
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
                                    "target_id": "ide-tab",
                                    "kind": "main_tab",
                                    "url": "https://vscode.dev/project",
                                    "title": "Web IDE",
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
                                "new_axtree_rev": req_json["axtree_rev"].as_u64().unwrap_or(1) + 1,
                                "message": "editor updated"
                            }),
                        ),
                        "/bridge/v1/wait_for" => (
                            200,
                            json!({
                                "target_id": req_json["target_id"],
                                "matched": true,
                                "elapsed_ms": 120,
                                "matched_condition": "text:Build succeeded",
                                "axtree_rev": 15
                            }),
                        ),
                        "/bridge/v1/read_console_and_errors" => (
                            200,
                            json!({
                                "target_id": req_json["target_id"],
                                "console_errors": [
                                    {
                                        "level": "error",
                                        "message": "Fetch failed with Bearer secret_bridge_leak_1",
                                        "source": "https://u:p@ide.example/app.js?token=leak_q",
                                        "line": 10,
                                        "timestamp_ms": 500
                                    }
                                ],
                                "failed_requests": [
                                    {
                                        "method": "POST",
                                        "url": "https://ide.example/api?api_key=leak_k&ok=1",
                                        "resource_type": "fetch",
                                        "status_code": 500,
                                        "error_text": "Cookie: sid=leak_c",
                                        "timestamp_ms": 501
                                    }
                                ],
                                "truncated": false
                            }),
                        ),
                        "/bridge/v1/screenshot_viewport" => (
                            200,
                            json!({
                                "target_id": req_json["target_id"],
                                "mime_type": "image/webp",
                                "data_base64": "UklGRh4AAABXRUJQVlA4",
                                "width": 1024,
                                "height": 640
                            }),
                        ),
                        "/bridge/v1/sidepanel_control" => (
                            200,
                            json!({
                                "is_open": true,
                                "current_url": null,
                                "ai_read_enabled": false
                            }),
                        ),
                        _ => (404, json!({ "error": "unknown bridge endpoint" })),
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

    // Wrapper checking `is_current_request_remote()` directly inside synchronous `PrismBackend`
    // (running on `tokio::task::spawn_blocking`) just like `prism-core` will.
    struct RemoteObservingBackend {
        inner: Arc<HybridSessionBackend>,
        observed_remote_flags: Arc<Mutex<Vec<bool>>>,
    }

    impl PrismBackend for RemoteObservingBackend {
        fn list_targets(&self) -> Result<ListTargetsOutput, McpBackendError> {
            self.observed_remote_flags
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
    let client = AuthenticatedSessionBridgeClient::from_endpoint(endpoint)
        .with_timeouts(Duration::from_secs(2), Duration::from_secs(2));
    let fallback = Arc::new(StubCoreAndExtBackend::new(true));
    let hybrid = Arc::new(HybridSessionBackend::new(
        client,
        fallback.clone(),
        Some(fallback),
    ));

    // CR-02: Direct `HybridSessionBackend::sidepanel_control` MUST fail closed on enablement
    // attempts without ever calling the live bridge.
    for blocked_input in [
        SidePanelControlInput {
            action: SidePanelAction::ToggleAiRead,
            url: None,
            ai_read_enabled: Some(true),
        },
        SidePanelControlInput {
            action: SidePanelAction::ToggleAiRead,
            url: None,
            ai_read_enabled: None,
        },
        SidePanelControlInput {
            action: SidePanelAction::Open,
            url: None,
            ai_read_enabled: Some(true),
        },
    ] {
        let hybrid_clone = Arc::clone(&hybrid);
        let res =
            tokio::task::spawn_blocking(move || hybrid_clone.sidepanel_control(blocked_input))
                .await
                .unwrap();
        assert!(
            matches!(res, Err(McpBackendError::SidePanelAiDisabled(_))),
            "expected ERR_SIDEPANEL_AI_DISABLED, got: {res:?}"
        );
    }
    assert!(
        recorded_calls
            .lock()
            .unwrap()
            .iter()
            .all(|c| c.path != "/bridge/v1/sidepanel_control"),
        "blocked sidepanel enablement MUST NEVER hit live Prism.app bridge"
    );

    // Start HTTP server with Remote OAuth enabled.
    let observed_flags = Arc::new(Mutex::new(Vec::new()));
    let observer = Arc::new(RemoteObservingBackend {
        inner: Arc::clone(&hybrid),
        observed_remote_flags: Arc::clone(&observed_flags),
    });
    let server = Arc::new(
        McpServer::with_config(observer, McpServerConfig::with_extensions())
            .with_extension_backend(Arc::clone(&hybrid) as Arc<dyn PrismExtensionBackend>),
    );

    let remote_host = "prism-ide.example.com";
    let oauth_cfg = RemoteMcpOAuthConfig::new(remote_host).unwrap();
    let oauth_mgr = Arc::new(RemoteOAuthManager::new(oauth_cfg));

    // Issue a real OAuth 2.1 access token with read + act + debug scopes.
    let reg = oauth_mgr
        .register_client(
            "Cloud IDE Agent",
            vec!["https://claude.ai/api/mcp/auth_callback".to_owned()],
        )
        .unwrap();
    let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
    let challenge = pkce_s256_challenge(verifier);
    let pending = oauth_mgr
        .create_pending_authorization(
            &reg.client_id,
            "https://claude.ai/api/mcp/auth_callback",
            "prism:read prism:act prism:debug",
            &challenge,
            "S256",
            None,
        )
        .unwrap();
    let (auth_code, _, _) = oauth_mgr
        .approve_authorization(
            &pending.request_id,
            vec![
                OAuthScope::PrismRead,
                OAuthScope::PrismAct,
                OAuthScope::PrismDebug,
            ],
        )
        .unwrap();
    let token_pair = oauth_mgr
        .exchange_code_for_token(
            &reg.client_id,
            &auth_code,
            "https://claude.ai/api/mcp/auth_callback",
            verifier,
        )
        .unwrap();
    let remote_bearer = token_pair.access_token;

    let token_path = unique_temp_path("remote-origin.token");
    let mut http_cfg = HttpServerConfig::new(0, &token_path);
    http_cfg.remote_oauth = Some(oauth_mgr);
    let handle = start_http_server(server, http_cfg).await.unwrap();
    let http_addr = handle.local_addr();
    let local_bearer = handle.token().as_str().to_owned();

    async fn post_mcp(
        addr: std::net::SocketAddr,
        host: &str,
        bearer: &str,
        payload: &Value,
    ) -> (u16, Value) {
        let body = serde_json::to_string(payload).unwrap();
        let raw_req = format!(
            "POST /mcp HTTP/1.1\r\n\
             Host: {host}\r\n\
             Authorization: Bearer {bearer}\r\n\
             Content-Type: application/json\r\n\
             Content-Length: {}\r\n\
             \r\n\
             {body}",
            body.len()
        );
        let mut s = TcpStream::connect(addr).await.unwrap();
        s.write_all(raw_req.as_bytes()).await.unwrap();
        s.flush().await.unwrap();
        let mut resp = Vec::new();
        s.read_to_end(&mut resp).await.unwrap();
        let text = String::from_utf8(resp).unwrap();
        let (head, resp_body) = text.split_once("\r\n\r\n").unwrap();
        let status: u16 = head
            .lines()
            .next()
            .unwrap()
            .split_whitespace()
            .nth(1)
            .unwrap()
            .parse()
            .unwrap();
        (status, serde_json::from_str(resp_body).unwrap())
    }

    // 1. Remote Host request -> `is_current_request_remote() == true`, `X-Prism-Request-Source: remote`,
    //    and `editor_write` forwards `is_remote_mcp: true` to `/bridge/v1/editor_write`.
    let (st, resp) = post_mcp(
        http_addr,
        remote_host,
        &remote_bearer,
        &json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": {
                "name": "prism_editor_write",
                "arguments": {
                    "target_id": "ide-tab",
                    "axtree_rev": 14,
                    "node_id": 9,
                    "content": "pub fn answer() -> u32 { 42 }\n",
                    "mode": "replace_all",
                    "source_origin": "https://claude.ai"
                }
            }
        }),
    )
    .await;
    assert_eq!(st, 200);
    assert_eq!(resp["result"]["isError"], json!(false));
    assert_eq!(
        resp["result"]["structuredContent"]["new_axtree_rev"],
        json!(15)
    );

    // Verify synchronous `spawn_blocking` backend observed `is_current_request_remote() == true`.
    assert!(
        *observed_flags.lock().unwrap().last().unwrap(),
        "sync backend must observe is_current_request_remote() == true for remote tunnel host"
    );

    // 2. Also exercise `prism_wait_for`, `prism_read_console_and_errors`, and `prism_screenshot_viewport`
    //    over the live Session Bridge.
    let (st, wait_resp) = post_mcp(
        http_addr,
        remote_host,
        &remote_bearer,
        &json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": {
                "name": "prism_wait_for",
                "arguments": {
                    "target_id": "ide-tab",
                    "text": "Build succeeded",
                    "timeout_ms": 3000
                }
            }
        }),
    )
    .await;
    assert_eq!(st, 200);
    assert_eq!(
        wait_resp["result"]["structuredContent"]["matched"],
        json!(true)
    );

    let (st, err_resp) = post_mcp(
        http_addr,
        remote_host,
        &remote_bearer,
        &json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": {
                "name": "prism_read_console_and_errors",
                "arguments": { "target_id": "ide-tab" }
            }
        }),
    )
    .await;
    assert_eq!(st, 200);
    let err_sc = &err_resp["result"]["structuredContent"];
    assert_eq!(err_sc["untrusted_web_content"], json!(true));
    let err_dump = serde_json::to_string(err_sc).unwrap();
    assert!(!err_dump.contains("secret_bridge_leak_1"));
    assert!(!err_dump.contains("leak_q"));
    assert!(!err_dump.contains("leak_k"));
    assert!(!err_dump.contains("leak_c"));
    assert!(err_dump.contains("ok=1"));

    let (st, shot_resp) = post_mcp(
        http_addr,
        remote_host,
        &remote_bearer,
        &json!({
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": {
                "name": "prism_screenshot_viewport",
                "arguments": {
                    "target_id": "ide-tab",
                    "format": "webp",
                    "quality": 70,
                    "max_width": 1024
                }
            }
        }),
    )
    .await;
    assert_eq!(st, 200);
    assert_eq!(
        shot_resp["result"]["structuredContent"]["mime_type"],
        json!("image/webp")
    );

    // 3. Local loopback request on the SAME server MUST observe `is_current_request_remote() == false`,
    //    `X-Prism-Request-Source: local`, and `is_remote_mcp: false`.
    let loopback_host = format!("127.0.0.1:{}", http_addr.port());
    let (st, local_resp) = post_mcp(
        http_addr,
        &loopback_host,
        &local_bearer,
        &json!({
            "jsonrpc": "2.0",
            "id": 5,
            "method": "tools/call",
            "params": {
                "name": "prism_editor_write",
                "arguments": {
                    "target_id": "ide-tab",
                    "axtree_rev": 15,
                    "content": "let local = true;",
                    "mode": "insert_at_cursor"
                }
            }
        }),
    )
    .await;
    assert_eq!(st, 200);
    assert_eq!(local_resp["result"]["isError"], json!(false));
    assert!(
        !*observed_flags.lock().unwrap().last().unwrap(),
        "sync backend must observe is_current_request_remote() == false for loopback request"
    );

    // Inspect recorded bridge calls to verify headers and payloads.
    let calls = recorded_calls.lock().unwrap().clone();
    let remote_ed = calls
        .iter()
        .find(|c| c.path == "/bridge/v1/editor_write" && c.body["mode"] == "replace_all")
        .expect("remote editor_write bridge call recorded");
    assert_eq!(remote_ed.source_header.as_deref(), Some("remote"));
    assert_eq!(remote_ed.body["is_remote_mcp"], json!(true));
    assert_eq!(remote_ed.body["node_id"], json!(9));
    assert_eq!(remote_ed.body["source_origin"], json!("https://claude.ai"));

    let local_ed = calls
        .iter()
        .find(|c| c.path == "/bridge/v1/editor_write" && c.body["mode"] == "insert_at_cursor")
        .expect("local editor_write bridge call recorded");
    assert_eq!(local_ed.source_header.as_deref(), Some("local"));
    assert_eq!(local_ed.body["is_remote_mcp"], json!(false));

    assert!(calls
        .iter()
        .any(|c| c.path == "/bridge/v1/wait_for" && c.source_header.as_deref() == Some("remote")));
    assert!(calls.iter().any(|c| {
        c.path == "/bridge/v1/read_console_and_errors"
            && c.source_header.as_deref() == Some("remote")
    }));
    assert!(calls.iter().any(|c| {
        c.path == "/bridge/v1/screenshot_viewport" && c.source_header.as_deref() == Some("remote")
    }));

    mock_bridge.abort();
    handle.shutdown().await;
}

#[tokio::test]
async fn screenshot_tools_emit_native_mcp_image_content_without_bloating_text_payload() {
    let backend = Arc::new(StubCoreAndExtBackend::new(true));
    let server = McpServer::with_config(backend.clone(), McpServerConfig::with_extensions())
        .with_extension_backend(backend);

    for (id, tool_name, arguments) in [
        (
            901,
            "prism_capture_screenshot",
            json!({ "target_id": "tab-normal", "selector": "canvas" }),
        ),
        (
            902,
            "prism_screenshot_viewport",
            json!({ "target_id": "tab-normal", "format": "png", "quality": 85, "max_width": 1280 }),
        ),
    ] {
        let resp = server
            .handle_value(json!({
                "jsonrpc": "2.0",
                "id": id,
                "method": "tools/call",
                "params": {
                    "name": tool_name,
                    "arguments": arguments
                }
            }))
            .await
            .unwrap();
        let result = resp.result.expect("screenshot tool call should succeed");
        assert_eq!(result["isError"], json!(false));

        let content = result["content"]
            .as_array()
            .expect("MCP content array must exist");
        assert_eq!(
            content.len(),
            2,
            "{tool_name} must return metadata text block + native MCP ImageContent block"
        );
        assert_eq!(content[0]["type"], json!("text"));
        let meta_text = content[0]["text"].as_str().unwrap();
        let meta_json: serde_json::Value =
            serde_json::from_str(meta_text).expect("content[0].text should be valid JSON metadata");
        assert_eq!(meta_json["image_attached"], json!(true));
        assert!(
            meta_json.get("data_base64").is_none(),
            "{tool_name} content[0].text must omit raw data_base64 to avoid blowing up model context"
        );
        assert!(meta_json["base64_length"].as_u64().unwrap_or(0) > 20);

        assert_eq!(content[1]["type"], json!("image"));
        assert_eq!(content[1]["mimeType"], json!("image/png"));
        assert!(
            content[1]["data"]
                .as_str()
                .unwrap()
                .starts_with("iVBORw0KGgo"),
            "{tool_name} content[1].data must carry the raw base64 image payload"
        );

        // structuredContent remains intact for backward compatibility.
        assert_eq!(result["structuredContent"]["mime_type"], json!("image/png"));
        assert!(result["structuredContent"]["data_base64"]
            .as_str()
            .unwrap()
            .starts_with("iVBORw0KGgo"));
    }
}
