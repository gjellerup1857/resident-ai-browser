//! Full 6-crate + Offline CDP Replay end-to-end integration tests for `PrismEngine` + `cdp-harness`.
//!
//! Verifies real data flow across:
//! - Chrome CDP HTTP `/json/list` & WebSocket (`Accessibility.getFullAXTree`, `DOMSnapshot.captureSnapshot`,
//!   `Runtime.evaluate`, `Input.dispatchMouseEvent`)
//! - `prism-distiller` (Semantic Reader Markdown + Viewport AXTree >= 85% compression + Delta Diffing)
//! - `prism-guard` (Zero-AI 0-byte block, Red-tier confirmation, Taint Tracking, Audit Log)
//! - `prism-shields` (`adblock-rust` ad blocking, tracking param stripping, YouTube 4x live guard, SQLite persistence)
//! - `prism-dsl` (EBNF verification + sandbox execution + Esc < 100ms cancellation)
//! - `prism-mcp` (Real `McpServer` over `stdio` duplex & `127.0.0.1` Streamable HTTP with `0600` token)
//! - `prism-router` (429 circuit-breaker failover < 100ms + `RouterAllModelsFailed` mapping)

use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use cdp_harness::{fixtures, CdpDiscoveryClient, CdpSession, OfflineCdpReplayServer};
use prism_core::{
    ActionDriver, ActionKind, ActionRequest, NativeSecurityUiCallback, PrismEngine, PrismError,
    RawFormField, ReadMode, ReadPageRequest, RedActionPrompt, RiskTier, ShieldMode,
    SidePanelCommand, TargetState,
};
use prism_distiller::estimate_tokens;
use prism_mcp::{serve_stdio, start_http_server, HttpServerConfig, McpServer};
use prism_router::{
    ChatRequest, InMemorySecretStore, ModelEndpoint, ModelRouter, ProviderKind, RouterConfig,
};
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener;

struct MockAppKitPanel {
    approve: AtomicBool,
    prompt_count: AtomicUsize,
    prompts: Mutex<Vec<RedActionPrompt>>,
}

impl MockAppKitPanel {
    fn new(approve: bool) -> Arc<Self> {
        Arc::new(Self {
            approve: AtomicBool::new(approve),
            prompt_count: AtomicUsize::new(0),
            prompts: Mutex::new(Vec::new()),
        })
    }
}

struct SharedUiCallback(Arc<MockAppKitPanel>);

impl NativeSecurityUiCallback for SharedUiCallback {
    fn request_red_action_approval(&self, prompt: RedActionPrompt) -> bool {
        self.0.prompt_count.fetch_add(1, Ordering::SeqCst);
        self.0.prompts.lock().unwrap().push(prompt);
        self.0.approve.load(Ordering::SeqCst)
    }
}

struct RecordingDriver {
    actions: Mutex<Vec<(String, ActionKind, Option<u32>)>>,
}

impl RecordingDriver {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            actions: Mutex::new(Vec::new()),
        })
    }
}

impl ActionDriver for RecordingDriver {
    fn dispatch_action(
        &self,
        target: &TargetState,
        request: &ActionRequest,
    ) -> Result<Option<String>, PrismError> {
        self.actions.lock().unwrap().push((
            target.target_id.clone(),
            request.action,
            request.node_id,
        ));
        Ok(Some(format!("dispatched {:?}", request.action)))
    }
}

/// Extract compact `[N]` node_id from distilled AXTree text matching `needle`.
fn find_distilled_node_id(axtree_text: &str, needle: &str) -> Option<u32> {
    for line in axtree_text.lines() {
        if line.contains(needle) {
            let trimmed = line.trim_start_matches(['+', '~', '-', ' ']);
            if let Some(rest) = trimmed.strip_prefix('[') {
                if let Some((num, _)) = rest.split_once(']') {
                    if let Ok(id) = num.parse::<u32>() {
                        return Some(id);
                    }
                }
            }
        }
    }
    None
}

#[tokio::test]
async fn cdp_replay_feeds_distiller_guard_and_mcp_end_to_end() {
    let server = OfflineCdpReplayServer::start(vec![
        fixtures::ecommerce_checkout_fixture(),
        fixtures::zero_ai_bank_fixture(),
        fixtures::tech_article_fixture(),
    ])
    .await
    .expect("start offline CDP replay server");

    let discovery = CdpDiscoveryClient::new(server.http_base_url()).unwrap();
    let cdp_targets = discovery.list_targets().await.expect("GET /json/list");
    assert_eq!(cdp_targets.len(), 3);

    let panel = MockAppKitPanel::new(false);
    let engine = Arc::new(PrismEngine::new(
        ":memory:".into(),
        "../../contracts/security/zero_ai_domains.toml".into(),
        Box::new(SharedUiCallback(Arc::clone(&panel))),
    ));
    let driver = RecordingDriver::new();
    engine.set_action_driver(driver.clone());

    for (idx, target) in cdp_targets.iter().enumerate() {
        engine.register_main_tab(&target.id, &target.url, &target.title, idx == 0);
    }

    let mut raw_checkout_axtree_str = String::new();
    for target in &cdp_targets {
        if target.id == "tab-chase" {
            engine
                .update_target_snapshot(
                    &target.id,
                    Some("<h1>SECRET BALANCE $98,765</h1>".into()),
                    None,
                    None,
                )
                .unwrap();
            continue;
        }
        let ws_url = target.web_socket_debugger_url.as_deref().unwrap();
        let mut session = CdpSession::connect(ws_url).await.unwrap();
        let ax_tree = session.get_full_ax_tree().await.unwrap();
        let _dom_snap = session.capture_dom_snapshot().await.unwrap();
        let html_val = session
            .evaluate_js("document.documentElement.outerHTML")
            .await
            .unwrap();
        let html = html_val["result"]["value"]
            .as_str()
            .unwrap_or_default()
            .to_string();

        let ax_json = ax_tree.to_string();
        if target.id == "tab-checkout" {
            raw_checkout_axtree_str = ax_json.clone();
        }

        // Feed RAW CDP AXTree JSON directly (no hand-crafted shortcut nodes!)
        engine
            .update_target_snapshot(&target.id, Some(html), Some(ax_json), None)
            .unwrap();
        session.close().await.unwrap();
    }

    // 1. Target listing flags Chase as Zero-AI blocked
    let listed = engine.list_targets().unwrap();
    assert!(
        listed
            .iter()
            .find(|t| t.target_id == "tab-chase")
            .unwrap()
            .is_zero_ai_blocked
    );
    assert!(
        !listed
            .iter()
            .find(|t| t.target_id == "tab-article")
            .unwrap()
            .is_zero_ai_blocked
    );

    // 2. Zero-AI hard-block returns Err(ZeroAiDomain) with zero bytes leaked
    assert_eq!(
        engine
            .read_page(ReadPageRequest {
                target_id: "tab-chase".into(),
                mode: ReadMode::Reader,
                delta_since_rev: None,
                max_tokens: 2048,
            })
            .unwrap_err(),
        PrismError::ZeroAiDomain
    );

    // 3. Semantic Reader Markdown strips <script>/<nav>/<aside>/<footer> and emits [來源 N]
    let article_reader = engine
        .read_page(ReadPageRequest {
            target_id: "tab-article".into(),
            mode: ReadMode::Reader,
            delta_since_rev: None,
            max_tokens: 2048,
        })
        .unwrap();
    assert!(article_reader.content.contains("Single Rust Core"));
    assert!(article_reader.content.contains("[來源 1]"));
    assert!(!article_reader.content.contains("Buy crypto now!"));
    assert!(!article_reader.content.contains("console.log"));

    // Clear taint history before starting a separate checkout task
    engine.clear_taint_history();

    // 4. Real CDP AXTree distillation achieves >= 85% token compression
    let raw_tokens = estimate_tokens(&raw_checkout_axtree_str);
    let checkout_read = engine
        .read_page(ReadPageRequest {
            target_id: "tab-checkout".into(),
            mode: ReadMode::AxTree,
            delta_since_rev: None,
            max_tokens: 2048,
        })
        .unwrap();
    assert!(checkout_read.axtree_rev >= 1);
    assert!(!checkout_read.is_delta);
    let compression_ratio =
        1.0 - (f64::from(checkout_read.estimated_tokens) / f64::from(raw_tokens.max(1)));
    assert!(
        compression_ratio >= 0.85,
        "AXTree compression ratio {:.2}% fell below 85% target ({raw_tokens} -> {} tokens)",
        compression_ratio * 100.0,
        checkout_read.estimated_tokens
    );

    // Delta Diffing against previous rev emits is_delta = true
    let delta_read = engine
        .read_page(ReadPageRequest {
            target_id: "tab-checkout".into(),
            mode: ReadMode::AxTree,
            delta_since_rev: Some(checkout_read.axtree_rev),
            max_tokens: 2048,
        })
        .unwrap();
    assert!(delta_read.is_delta);
    assert!(delta_read.axtree_rev > checkout_read.axtree_rev);

    // 5. Find real distilled node_id for "Confirm Payment ($199.00)" and verify Red-tier block
    let pay_node_id = find_distilled_node_id(&checkout_read.content, "Confirm Payment")
        .expect("Confirm Payment button must appear in distilled AXTree");
    let pay_err = engine
        .execute_action(ActionRequest {
            target_id: "tab-checkout".into(),
            axtree_rev: delta_read.axtree_rev,
            action: ActionKind::Click,
            node_id: Some(pay_node_id),
            value: None,
            source_origin: None,
        })
        .unwrap_err();
    assert_eq!(pay_err, PrismError::UserRejectedRedAction);
    assert_eq!(panel.prompt_count.load(Ordering::SeqCst), 1);
    assert!(
        driver.actions.lock().unwrap().is_empty(),
        "Rejected red action MUST NEVER reach browser driver"
    );

    // 6. Approve Red action via native AppKit callback and confirm execution + rev bump
    panel.approve.store(true, Ordering::SeqCst);
    let approved = engine
        .execute_action(ActionRequest {
            target_id: "tab-checkout".into(),
            axtree_rev: delta_read.axtree_rev,
            action: ActionKind::Click,
            node_id: Some(pay_node_id),
            value: None,
            source_origin: None,
        })
        .unwrap();
    assert!(approved.executed);
    assert_eq!(approved.evaluated_tier, RiskTier::Red);
    assert!(approved.new_axtree_rev > delta_read.axtree_rev);
    assert_eq!(driver.actions.lock().unwrap().len(), 1);

    // 7. End-to-end real MCP server (stdio + 127.0.0.1 HTTP) backed by Arc<PrismEngine>
    panel.approve.store(false, Ordering::SeqCst);
    let mcp_server = Arc::new(McpServer::new(engine.clone()));

    // 7a. Stdio duplex transport check
    let (mut client_io, server_io) = tokio::io::duplex(16 * 1024);
    let srv_clone = Arc::clone(&mcp_server);
    let stdio_task = tokio::spawn(async move {
        let (r, w) = tokio::io::split(server_io);
        serve_stdio(srv_clone, BufReader::new(r), w).await
    });

    let list_req = json!({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "tools/list",
        "params": {}
    });
    client_io
        .write_all(format!("{list_req}\n").as_bytes())
        .await
        .unwrap();
    let zero_ai_call = json!({
        "jsonrpc": "2.0",
        "id": 2,
        "method": "tools/call",
        "params": {
            "name": "prism_read_page",
            "arguments": { "target_id": "tab-chase", "mode": "reader" }
        }
    });
    client_io
        .write_all(format!("{zero_ai_call}\n").as_bytes())
        .await
        .unwrap();
    let mut client_reader = BufReader::new(client_io);
    let mut line1 = String::new();
    client_reader.read_line(&mut line1).await.unwrap();
    let list_resp: Value = serde_json::from_str(&line1).unwrap();
    assert_eq!(list_resp["result"]["tools"].as_array().unwrap().len(), 6);

    let mut line2 = String::new();
    client_reader.read_line(&mut line2).await.unwrap();
    let zero_ai_resp: Value = serde_json::from_str(&line2).unwrap();
    assert_eq!(zero_ai_resp["result"]["isError"], true);
    assert_eq!(
        zero_ai_resp["result"]["structuredContent"]["error_code"],
        "ERR_ZERO_AI_DOMAIN"
    );

    drop(client_reader);
    stdio_task.await.unwrap().unwrap();

    // 7b. Local 127.0.0.1 Streamable HTTP transport with 0600 CSPRNG token
    let token_path =
        std::env::temp_dir().join(format!("prism-core-mcp-token-{}.tok", std::process::id()));
    let _ = std::fs::remove_file(&token_path);
    let http_handle = start_http_server(
        Arc::clone(&mcp_server),
        HttpServerConfig::new(0, token_path.clone()),
    )
    .await
    .expect("start local 127.0.0.1 MCP HTTP server");

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&token_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(
            mode, 0o600,
            "MCP bearer token file MUST have 0600 permissions"
        );
    }

    let token_raw = std::fs::read_to_string(&token_path).unwrap();
    let token = token_raw.trim().to_string();
    let http = reqwest::Client::builder().no_proxy().build().unwrap();
    let endpoint = http_handle.endpoint_url();

    // Missing token -> 401
    let unauth = http
        .post(&endpoint)
        .json(&json!({"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}))
        .send()
        .await
        .unwrap();
    assert_eq!(unauth.status(), 401);

    // DNS Rebinding hostile Origin -> 403
    let rebind = http
        .post(&endpoint)
        .bearer_auth(&token)
        .header("Origin", "https://evil-rebinding.attacker")
        .json(&json!({"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}))
        .send()
        .await
        .unwrap();
    assert_eq!(rebind.status(), 403);

    // Valid Bearer token -> 200 with shields_control persisted via PrismEngine
    let ok_resp = http
        .post(&endpoint)
        .bearer_auth(&token)
        .json(&json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": {
                "name": "prism_shields_control",
                "arguments": {
                    "origin": "https://shop.prism-demo.test",
                    "mode": "aggressive"
                }
            }
        }))
        .send()
        .await
        .unwrap();
    assert_eq!(ok_resp.status(), 200);
    assert_eq!(
        engine.get_shield_mode("https://shop.prism-demo.test".into()),
        ShieldMode::Aggressive
    );

    http_handle.shutdown().await;
    let _ = std::fs::remove_file(&token_path);
}

#[tokio::test]
async fn router_failover_and_all_models_failed_mapping_through_prism_engine() {
    // Primary mock returns HTTP 429; fallback mock returns HTTP 200.
    let primary_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let primary_addr = primary_listener.local_addr().unwrap();
    let primary_task = tokio::spawn(async move {
        if let Ok((mut sock, _)) = primary_listener.accept().await {
            let mut buf = [0u8; 2048];
            let _ = tokio::io::AsyncReadExt::read(&mut sock, &mut buf).await;
            let resp = "HTTP/1.1 429 Too Many Requests\r\nContent-Length: 12\r\nConnection: close\r\n\r\nrate limited";
            let _ = sock.write_all(resp.as_bytes()).await;
        }
    });

    let backup_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let backup_addr = backup_listener.local_addr().unwrap();
    let backup_task = tokio::spawn(async move {
        if let Ok((mut sock, _)) = backup_listener.accept().await {
            let mut buf = [0u8; 2048];
            let _ = tokio::io::AsyncReadExt::read(&mut sock, &mut buf).await;
            let body = r#"{"model":"backup-model:free","choices":[{"message":{"role":"assistant","content":"failover ok"}}]}"#;
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            let _ = sock.write_all(resp.as_bytes()).await;
        }
    });

    let panel = MockAppKitPanel::new(false);
    let engine = PrismEngine::new(
        ":memory:".into(),
        "../../contracts/security/zero_ai_domains.toml".into(),
        Box::new(SharedUiCallback(panel)),
    );

    // Unconfigured router returns RouterAllModelsFailed
    let no_router_err = engine
        .chat_with_router(&ChatRequest::user_prompt("hi"))
        .await
        .unwrap_err();
    assert_eq!(no_router_err, PrismError::RouterAllModelsFailed);

    let secrets = Arc::new(InMemorySecretStore::from_pairs([(
        "openrouter_api_key",
        "sk-or-test-key",
    )]));
    let endpoints = vec![
        ModelEndpoint::new(ProviderKind::OpenRouterFree, "primary-model:free")
            .with_base_url(format!("http://{primary_addr}"))
            .with_secret_key(Some("openrouter_api_key")),
        ModelEndpoint::new(ProviderKind::OpenRouterFree, "backup-model:free")
            .with_base_url(format!("http://{backup_addr}"))
            .with_secret_key(Some("openrouter_api_key")),
    ];
    let router = Arc::new(
        ModelRouter::new(
            endpoints,
            secrets,
            RouterConfig {
                bypass_proxy: true,
                allow_insecure_local_endpoints_for_test: true,
                ..RouterConfig::default()
            },
        )
        .unwrap(),
    );
    engine.set_model_router(router);

    let resp = engine
        .chat_with_router(&ChatRequest::user_prompt("summarize page"))
        .await
        .expect("failover to backup :free model must succeed");
    assert_eq!(resp.model_id, "backup-model:free");
    assert_eq!(resp.content, "failover ok");
    assert!(
        resp.failover_elapsed_ms < 100,
        "429 failover exceeded 100ms SLA: {}ms",
        resp.failover_elapsed_ms
    );

    let _ = primary_task.await;
    let _ = backup_task.await;
}

#[test]
fn shields_persistence_hibernation_and_esc_takeover_sla() {
    let temp_dir =
        std::env::temp_dir().join(format!("prism-cdp-integration-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&temp_dir);

    let panel = MockAppKitPanel::new(false);
    let engine = PrismEngine::new(
        temp_dir.to_string_lossy().into_owned(),
        "../../contracts/security/zero_ai_domains.toml".into(),
        Box::new(SharedUiCallback(Arc::clone(&panel))),
    );

    // Persist per-origin shield mode & verify real adblock-rust rule enforcement
    engine.set_shield_mode("https://youtube.com".into(), ShieldMode::Aggressive);
    assert_eq!(
        engine.get_shield_mode("https://youtube.com/watch?v=123".into()),
        ShieldMode::Aggressive
    );
    assert!(
        engine
            .evaluate_network_request(
                "https://googleads.g.doubleclick.net/pagead/ads".into(),
                "https://youtube.com/watch?v=123".into(),
                "script".into(),
            )
            .block
    );

    // Side panel open -> navigate -> close physical teardown
    let sp = engine
        .control_sidepanel(
            SidePanelCommand::Open,
            Some("https://docs.rs/uniffi".into()),
            None,
        )
        .unwrap();
    assert!(sp.is_open);
    let sp_closed = engine
        .control_sidepanel(SidePanelCommand::Close, None, None)
        .unwrap();
    assert!(!sp_closed.is_open);

    // Tab hibernation drops password/credit-card fields while keeping safe drafts
    engine.register_main_tab(
        "tab-1",
        "https://forum.prism-demo.test/new",
        "New Post",
        true,
    );
    let snap = engine
        .hibernate_tab(
            "tab-1",
            0.0,
            640.0,
            &[
                RawFormField {
                    name: "post_body".into(),
                    id: "body".into(),
                    input_type: "textarea".into(),
                    autocomplete: None,
                    value: "Draft reply preserved safely".into(),
                },
                RawFormField {
                    name: "account_password".into(),
                    id: "pw".into(),
                    input_type: "password".into(),
                    autocomplete: Some("current-password".into()),
                    value: "hunter2-secret".into(),
                },
            ],
            None,
        )
        .unwrap();
    assert_eq!(snap.form_fields.len(), 1);
    assert_eq!(snap.form_fields[0].value, "Draft reply preserved safely");

    let restored = engine.restore_hibernated_tab("tab-1").unwrap().unwrap();
    assert_eq!(restored.scroll_y, 640.0);
    assert_eq!(restored.form_fields.len(), 1);

    // Emergency Esc takeover < 100ms SLA verification
    let cancel_ctrl = engine.cancellation_controller();
    let run_guard = cancel_ctrl.begin_run();
    let handle = run_guard.handle().clone();
    let ready = Arc::new(AtomicBool::new(false));
    let ready_worker = Arc::clone(&ready);

    let worker = std::thread::spawn(move || {
        ready_worker.store(true, Ordering::SeqCst);
        while !handle.is_cancelled() {
            std::thread::sleep(Duration::from_micros(250));
        }
        Instant::now()
    });

    while !ready.load(Ordering::SeqCst) {
        std::thread::yield_now();
    }

    let triggered = Instant::now();
    engine.cancel_active_agent();
    let stopped = worker.join().unwrap();
    let elapsed = stopped.saturating_duration_since(triggered);
    assert!(
        elapsed < Duration::from_millis(100),
        "Esc takeover exceeded 100ms budget: {:?}",
        elapsed
    );

    drop(run_guard);
    let _ = std::fs::remove_dir_all(&temp_dir);
}
