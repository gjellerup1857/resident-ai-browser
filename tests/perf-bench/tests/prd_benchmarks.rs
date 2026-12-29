//! PRD §2 Quantitative Performance Acceptance Benchmarks for Project Prism Rust Core.
//!
//! Verifies all Rust-core PRD KPI gates:
//! 1. `prism-shields` (30,000+ rules): `evaluate_network_request` average latency `< 100µs` (`< 0.1ms`)
//! 2. `prism-distiller`: Large-page CDP AXTree token compression `>= 85%`
//! 3. `prism-router`: Local mock HTTP 429 `:free` circuit-breaker failover `< 100ms`
//! 4. `prism-core`: `cancel_active_agent()` Esc emergency hardware takeover `< 100ms`

use std::fmt::Write as _;
use std::sync::Arc;
use std::time::{Duration, Instant};

use prism_core::{NativeSecurityUiCallback, PrismEngine, PrismError, RedActionPrompt};
use prism_distiller::{estimate_tokens, AxTreeDistillRequest, AxTreeDistiller, ViewportRect};
use prism_router::{
    ChatRequest, CircuitStateKind, InMemorySecretStore, ModelEndpoint, ModelRouter, RouterConfig,
    SecretStore,
};
use prism_shields::ShieldsEngine;
use serde_json::{json, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

// ============================================================================
// 1. Prism Shields (30,000+ rules) -> < 100µs (0.1ms) average per evaluation
// ============================================================================

#[test]
fn bench_prism_shields_30k_rules_under_100us() {
    let mut filter_list = String::with_capacity(1_800_000);
    for i in 0..25_000usize {
        let _ = writeln!(filter_list, "||ad-network-{i}.bench-tracker.invalid^");
    }
    for i in 0..5_500usize {
        let _ = writeln!(
            filter_list,
            "/pixel-beacon-{i}/collect.gif$image,third-party"
        );
    }

    let compile_start = Instant::now();
    let engine = ShieldsEngine::from_filter_list(&filter_list, true, false);
    let compile_elapsed = compile_start.elapsed();
    let rule_count = engine.loaded_rule_count();
    assert!(
        rule_count >= 30_000,
        "expected >= 30,000 loaded filter rules, got {rule_count}"
    );

    let samples = [
        (
            "https://googleads.g.doubleclick.net/pagead/ads?client=ca-pub-42",
            "https://news.example.com/world",
            "script",
            true,
        ),
        (
            "https://ad-network-18420.bench-tracker.invalid/slot.js",
            "https://news.example.com/world",
            "script",
            true,
        ),
        (
            "https://news.example.com/assets/article.bundle.js",
            "https://news.example.com/world",
            "script",
            false,
        ),
        (
            "https://cdn.example.net/media/hero-image.webp",
            "https://news.example.com/world",
            "image",
            false,
        ),
        (
            "https://manifest.googlevideo.com/api/manifest/hls_variant/file/index.m3u8",
            "https://www.youtube.com/live/channelLive",
            "xhr",
            false,
        ),
    ];

    // Warm-up pass
    for &(req, src, rtype, expected_block) in &samples {
        let decision = engine.evaluate_network_request(req, src, rtype);
        assert_eq!(decision.block, expected_block);
    }

    const ITERATIONS: usize = 2_000;
    let mut blocked_hits = 0usize;
    let start = Instant::now();
    for i in 0..ITERATIONS {
        let (req, src, rtype, _) = samples[i % samples.len()];
        let decision = engine.evaluate_network_request(req, src, rtype);
        if decision.block {
            blocked_hits += 1;
        }
    }
    let elapsed = start.elapsed();
    assert_eq!(blocked_hits, 800);

    let avg_us = elapsed.as_secs_f64() * 1_000_000.0 / (ITERATIONS as f64);
    let mode_label = if cfg!(debug_assertions) {
        "debug"
    } else {
        "release"
    };
    eprintln!(
        "[PRD-BENCH][prism-shields][{mode_label}] rules={rule_count}, compile_ms={:.1}, iters={ITERATIONS}, total={elapsed:?}, avg={avg_us:.2}µs/eval (PRD gate: < 100.00µs)",
        compile_elapsed.as_secs_f64() * 1_000.0
    );

    #[cfg(not(debug_assertions))]
    assert!(
        avg_us < 100.0,
        "PRD KPI FAILED: release average prism-shields evaluation {avg_us:.2}µs exceeded 100µs (0.1ms)"
    );

    // In debug builds, `adblock` 0.14 performs O(N) `debug_assert!(self.is_sorted())` per lookup.
    #[cfg(debug_assertions)]
    assert!(
        avg_us < 20_000.0,
        "debug prism-shields evaluation {avg_us:.2}µs regressed past sanity ceiling"
    );
}

// ============================================================================
// 2. Prism Distiller -> Large-page AXTree Token compression >= 85%
// ============================================================================

struct LargeCdpPageBuilder {
    nodes: Vec<Value>,
    next_id: usize,
    next_backend: i64,
}

impl LargeCdpPageBuilder {
    fn new() -> Self {
        Self {
            nodes: Vec::with_capacity(600),
            next_id: 1,
            next_backend: 1000,
        }
    }

    fn push(
        &mut self,
        parent_id: Option<usize>,
        role: &str,
        name: &str,
        ignored: bool,
        bounds: Option<(f64, f64, f64, f64)>,
        extra_props: Vec<Value>,
    ) -> usize {
        let id = self.next_id;
        let backend_id = self.next_backend;
        self.next_id += 1;
        self.next_backend += 1;

        let mut props = vec![
            json!({
                "name": "focusable",
                "value": {
                    "type": "boolean",
                    "value": matches!(role, "button" | "link" | "textbox" | "searchbox" | "combobox" | "checkbox")
                }
            }),
            json!({ "name": "focused", "value": { "type": "boolean", "value": false } }),
        ];
        props.extend(extra_props);

        let mut node = json!({
            "nodeId": id.to_string(),
            "ignored": ignored,
            "role": { "type": "role", "value": role },
            "chromeRole": { "type": "internalRole", "value": 100 + (id % 64) },
            "name": { "type": "computedString", "value": name },
            "properties": props,
            "childIds": [],
            "backendDOMNodeId": backend_id,
            "frameId": "MAIN_FRAME_BENCH"
        });
        if let Some(pid) = parent_id {
            node["parentId"] = json!(pid.to_string());
        }
        if let Some((x, y, w, h)) = bounds {
            node["bounds"] = json!({ "x": x, "y": y, "width": w, "height": h });
        }
        self.nodes.push(node);
        id
    }

    fn finish(self) -> (usize, String) {
        let count = self.nodes.len();
        let json = serde_json::to_string(&json!({ "nodes": self.nodes }))
            .expect("serialize large CDP AXTree");
        (count, json)
    }
}

fn build_large_ecommerce_page_cdp_axtree() -> (usize, String) {
    let mut b = LargeCdpPageBuilder::new();
    let root = b.push(
        None,
        "RootWebArea",
        "Prism Store — Apple Silicon Pro Workstation Catalog & Checkout",
        false,
        Some((0.0, 0.0, 1440.0, 6400.0)),
        vec![json!({ "name": "url", "value": { "type": "string", "value": "https://shop.projectprism.test/workstations" } })],
    );

    // 10 in-viewport interactive controls
    b.push(
        Some(root),
        "searchbox",
        "Search catalog",
        false,
        Some((180.0, 18.0, 440.0, 36.0)),
        vec![],
    );
    b.push(
        Some(root),
        "link",
        "Shopping Cart (2)",
        false,
        Some((1260.0, 18.0, 120.0, 36.0)),
        vec![json!({ "name": "url", "value": { "type": "string", "value": "https://shop.projectprism.test/cart" } })],
    );
    b.push(
        Some(root),
        "heading",
        "MacBook Pro M4 Max Configuration",
        false,
        Some((80.0, 96.0, 640.0, 42.0)),
        vec![json!({ "name": "level", "value": { "type": "integer", "value": 1 } })],
    );

    let form = b.push(
        Some(root),
        "form",
        "Order Form",
        false,
        Some((80.0, 160.0, 620.0, 480.0)),
        vec![json!({ "name": "method", "value": { "type": "string", "value": "POST" } })],
    );
    for (idx, (role, label)) in [
        ("textbox", "Work Email"),
        ("combobox", "Unified Memory"),
        ("combobox", "SSD Storage"),
        ("checkbox", "Add AppleCare+"),
        ("button", "Compare Specs"),
        ("button", "Save Draft"),
        ("button", "Checkout"),
    ]
    .iter()
    .enumerate()
    {
        b.push(
            Some(form),
            role,
            label,
            false,
            Some((100.0, 190.0 + (idx as f64) * 52.0, 320.0, 38.0)),
            vec![],
        );
    }

    // 180 in-viewport structural wrappers + duplicate StaticText / InlineTextBox nodes
    for i in 0..60 {
        let wrapper = b.push(
            Some(root),
            "generic",
            "",
            false,
            Some((760.0, 100.0 + (i as f64) * 11.0, 580.0, 16.0)),
            vec![],
        );
        let static_text = b.push(
            Some(wrapper),
            "StaticText",
            &format!("Specification Row #{i}: Hardware Accelerated Media Engine & ProMotion 120Hz"),
            false,
            Some((760.0, 100.0 + (i as f64) * 11.0, 560.0, 14.0)),
            vec![],
        );
        b.push(
            Some(static_text),
            "InlineTextBox",
            &format!("Specification Row #{i}"),
            false,
            Some((760.0, 100.0 + (i as f64) * 11.0, 260.0, 14.0)),
            vec![],
        );
    }

    // 100 ignored decorative SVG / aria-hidden / analytics nodes
    for i in 0..100 {
        b.push(
            Some(root),
            "button",
            &format!("Decorative SVG Badge {i}"),
            true,
            Some((16.0, 80.0 + (i as f64) * 6.0, 18.0, 18.0)),
            vec![],
        );
    }

    // Hidden promotional drawer with 40 child nodes
    let hidden_drawer = b.push(
        Some(root),
        "dialog",
        "Hidden Promo Modal",
        false,
        Some((120.0, 120.0, 480.0, 420.0)),
        vec![json!({ "name": "hidden", "value": { "type": "boolean", "value": true } })],
    );
    for i in 0..40 {
        b.push(
            Some(hidden_drawer),
            "button",
            &format!("Apply Promo Code #{i}"),
            false,
            Some((140.0, 160.0 + (i as f64) * 10.0, 220.0, 30.0)),
            vec![],
        );
    }

    // 180 off-viewport product recommendations & customer reviews (y >= 1600)
    for i in 0..180 {
        b.push(
            Some(root),
            "link",
            &format!("Customer Review #{i} — Verified Apple Silicon Performance Benchmark"),
            false,
            Some((80.0, 1600.0 + (i as f64) * 28.0, 720.0, 24.0)),
            vec![json!({
                "name": "url",
                "value": { "type": "string", "value": format!("https://shop.projectprism.test/reviews/{i}") }
            })],
        );
    }

    b.finish()
}

#[test]
fn bench_prism_distiller_large_page_axtree_compression_gte_85_percent() {
    let (raw_node_count, raw_cdp_json) = build_large_ecommerce_page_cdp_axtree();
    let raw_tokens = estimate_tokens(&raw_cdp_json);
    assert!(raw_node_count >= 500, "expected >= 500 raw CDP nodes");

    let mut distiller = AxTreeDistiller::new();
    let req = AxTreeDistillRequest::new("tab-bench", ViewportRect::default_desktop())
        .with_max_tokens(2048);

    let start = Instant::now();
    let distilled = distiller
        .distill_cdp_json(&raw_cdp_json, &req)
        .expect("distill large CDP AXTree");
    let distill_elapsed = start.elapsed();

    let compression_pct = (1.0 - (distilled.estimated_tokens as f64 / raw_tokens as f64)) * 100.0;

    // Also measure incremental delta pass when page is unchanged.
    let delta_req = AxTreeDistillRequest::new("tab-bench", ViewportRect::default_desktop())
        .with_delta_since(Some(distilled.axtree_rev))
        .with_max_tokens(2048);
    let delta = distiller
        .distill_cdp_json(&raw_cdp_json, &delta_req)
        .expect("distill delta CDP AXTree");
    assert!(delta.is_delta);

    eprintln!(
        "[PRD-BENCH][prism-distiller] raw_nodes={raw_node_count}, distilled_nodes={}, raw_tokens={raw_tokens}, distilled_tokens={}, delta_tokens={}, compression={compression_pct:.2}%, latency={distill_elapsed:?} (PRD gate: >= 85.00%)",
        distilled.nodes.len(),
        distilled.estimated_tokens,
        delta.estimated_tokens
    );

    assert!(
        compression_pct >= 85.0,
        "PRD KPI FAILED: AXTree token compression {compression_pct:.2}% is below 85% gate"
    );
    assert!(
        delta.estimated_tokens <= distilled.estimated_tokens,
        "delta payload should not exceed full distilled snapshot"
    );
}

// ============================================================================
// 3. Prism Router -> Local mock HTTP 429 `:free` circuit-breaker failover < 100ms
// ============================================================================

async fn spawn_static_http_server(status_code: u16, reason: &'static str, body: String) -> String {
    let listener = TcpListener::bind("127.0.0.1:0")
        .await
        .expect("bind local mock LLM listener");
    let addr = listener.local_addr().expect("mock local_addr");

    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let body_clone = body.clone();
            tokio::spawn(async move {
                let mut buf = [0u8; 4096];
                let mut total = Vec::new();
                loop {
                    match stream.read(&mut buf).await {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            total.extend_from_slice(&buf[..n]);
                            if total.windows(4).any(|w| w == b"\r\n\r\n") {
                                break;
                            }
                        }
                    }
                }
                let response = format!(
                    "HTTP/1.1 {status_code} {reason}\r\n\
                     Content-Type: application/json\r\n\
                     Content-Length: {}\r\n\
                     Connection: close\r\n\r\n\
                     {body_clone}",
                    body_clone.len()
                );
                let _ = stream.write_all(response.as_bytes()).await;
                let _ = stream.shutdown().await;
            });
        }
    });

    format!("http://{addr}")
}

#[tokio::test]
async fn bench_prism_router_429_circuit_breaker_failover_under_100ms() {
    let primary_base = spawn_static_http_server(
        429,
        "Too Many Requests",
        r#"{"error":{"code":429,"message":"rate_limited"}}"#.to_owned(),
    )
    .await;

    let backup_model = "google/gemma-3-27b-it:free";
    let backup_body = json!({
        "model": backup_model,
        "choices": [{
            "index": 0,
            "message": { "role": "assistant", "content": "Failover succeeded cleanly." }
        }],
        "usage": { "prompt_tokens": 12, "completion_tokens": 5, "total_tokens": 17 }
    })
    .to_string();
    let backup_base = spawn_static_http_server(200, "OK", backup_body).await;

    let secrets: Arc<dyn SecretStore> = Arc::new(InMemorySecretStore::from_pairs([(
        "openrouter_api_key",
        "sk-or-bench-ephemeral-secret",
    )]));

    let endpoints = vec![
        ModelEndpoint::openrouter_free("meta-llama/llama-3.3-70b-instruct:free")
            .with_id("bench-or-primary")
            .with_base_url(&primary_base)
            .with_priority(1),
        ModelEndpoint::openrouter_free(backup_model)
            .with_id("bench-or-backup")
            .with_base_url(&backup_base)
            .with_priority(2),
    ];

    let config = RouterConfig {
        bypass_proxy: true,
        allow_insecure_local_endpoints_for_test: true,
        ..RouterConfig::default()
    };
    let router = ModelRouter::new(endpoints, secrets, config).expect("build ModelRouter");

    let wall_start = Instant::now();
    let resp = router
        .chat(&ChatRequest::user_prompt("Benchmark 429 failover"))
        .await
        .expect("router must fail over to backup :free endpoint on 429");
    let wall_elapsed = wall_start.elapsed();

    assert_eq!(resp.endpoint_id, "bench-or-backup");
    assert_eq!(resp.model_id, backup_model);
    assert_eq!(resp.attempts, 2);
    assert_eq!(
        router
            .circuit_breaker()
            .snapshot("bench-or-primary", Instant::now())
            .state,
        CircuitStateKind::Open
    );

    eprintln!(
        "[PRD-BENCH][prism-router] 429 failover_us={}µs ({}ms), total_ms={}ms, wall={wall_elapsed:?}, primary_circuit=Open (PRD gate: < 100ms)",
        resp.failover_elapsed_us, resp.failover_elapsed_ms, resp.total_elapsed_ms
    );

    assert!(
        resp.failover_elapsed_ms < 100,
        "PRD KPI FAILED: 429 failover switch took {}ms (>= 100ms)",
        resp.failover_elapsed_ms
    );
    assert!(
        resp.total_elapsed_ms < 100,
        "PRD KPI FAILED: end-to-end loopback 429 failover took {}ms (>= 100ms)",
        resp.total_elapsed_ms
    );
}

// ============================================================================
// 4. Prism Core -> `cancel_active_agent()` Esc emergency takeover < 100ms
// ============================================================================

struct DenyAllUiCallback;

impl NativeSecurityUiCallback for DenyAllUiCallback {
    fn request_red_action_approval(&self, _prompt: RedActionPrompt) -> bool {
        false
    }
}

#[tokio::test]
async fn bench_prism_core_esc_emergency_cancel_under_100ms() {
    let zero_ai_path = format!(
        "{}/../../contracts/security/zero_ai_domains.toml",
        env!("CARGO_MANIFEST_DIR")
    );
    let engine = Arc::new(PrismEngine::new(
        ":memory:".to_owned(),
        zero_ai_path,
        Box::new(DenyAllUiCallback),
    ));
    engine.register_main_tab(
        "tab-cancel-bench",
        "https://docs.projectprism.test/guide",
        "Cancel Benchmark",
        true,
    );

    // Part A: Async agent loop cancellation latency via `CancellationController`.
    let controller = engine.cancellation_controller();
    let run_guard = controller.begin_run();
    let run_handle = run_guard.handle().clone();
    let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();

    let async_task = tokio::spawn(async move {
        let _ = ready_tx.send(());
        tokio::select! {
            _ = run_handle.cancelled() => Instant::now(),
            _ = tokio::time::sleep(Duration::from_secs(10)) => {
                panic!("async agent run did not observe Esc cancellation");
            }
        }
    });

    ready_rx.await.expect("async worker ready");
    let async_trigger = Instant::now();
    engine.cancel_active_agent();
    let async_stopped = async_task.await.expect("async task joined");
    let async_elapsed = async_stopped.saturating_duration_since(async_trigger);
    drop(run_guard);

    // Part B: Real running `PrismEngine::run_dsl` with `wait 5000 ms;` aborted by `cancel_active_agent()`.
    let engine_bg = Arc::clone(&engine);
    let trigger_thread = std::thread::spawn(move || {
        // Wait until the DSL execution registers itself as an active run.
        let wait_deadline = Instant::now() + Duration::from_secs(2);
        while engine_bg.cancellation_controller().active_count() == 0 {
            assert!(
                Instant::now() < wait_deadline,
                "timed out waiting for DSL run to become active"
            );
            std::thread::sleep(Duration::from_millis(1));
        }
        let t0 = Instant::now();
        engine_bg.cancel_active_agent();
        t0
    });

    let blocking_dsl = r#"
        policy { allow_origins: ["https://docs.projectprism.test"]; }
        use @active_tab;
        wait 5000 ms;
    "#;
    let dsl_res = engine.run_dsl(blocking_dsl.to_owned(), 10);
    let dsl_stopped = Instant::now();
    let dsl_trigger = trigger_thread.join().expect("cancel trigger thread");
    let dsl_elapsed = dsl_stopped.saturating_duration_since(dsl_trigger);

    assert_eq!(dsl_res, Err(PrismError::InternalError));

    eprintln!(
        "[PRD-BENCH][prism-core] Esc cancel async_takeover={async_elapsed:?}, dsl_takeover={dsl_elapsed:?} (PRD gate: < 100ms)"
    );

    assert!(
        async_elapsed < Duration::from_millis(100),
        "PRD KPI FAILED: async Esc cancellation took {async_elapsed:?} (>= 100ms)"
    );
    assert!(
        dsl_elapsed < Duration::from_millis(100),
        "PRD KPI FAILED: DSL Esc cancellation took {dsl_elapsed:?} (>= 100ms)"
    );
}
