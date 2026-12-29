//! Real asynchronous HTTP integration tests for `prism-router` backed by
//! local `tokio::net::TcpListener` mock servers.

use prism_router::{
    AttemptFailureKind, ChatMessage, ChatRequest, CircuitStateKind, InMemorySecretStore,
    ModelEndpoint, ModelRouter, ProviderKind, RedactedSecret, RouterConfig, RouterError,
    SecretStore, MAX_LLM_RESPONSE_BYTES,
};
use serde_json::{json, Value};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::Mutex;

#[derive(Debug, Clone)]
struct CapturedRequest {
    request_line: String,
    headers: Vec<(String, String)>,
    body: String,
}

#[derive(Clone)]
enum MockAction {
    Json {
        status: u16,
        reason: &'static str,
        body: String,
        header_delay: Duration,
    },
    ChunkedBodyDelay {
        body: String,
        first_chunk_delay: Duration,
    },
    Redirect {
        status: u16,
        reason: &'static str,
        location: String,
    },
    OversizedContentLength {
        declared_length: String,
        body_delay: Duration,
    },
    StreamingChunked {
        chunk_payload: String,
        chunk_count: usize,
        inter_chunk_delay: Duration,
        chunks_written: Arc<AtomicUsize>,
    },
}

struct MockServer {
    base_url: String,
    hits: Arc<AtomicUsize>,
    captured: Arc<Mutex<Vec<CapturedRequest>>>,
    action: Arc<Mutex<MockAction>>,
}

impl MockServer {
    async fn start(initial_action: MockAction) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind loopback mock server");
        let addr = listener.local_addr().expect("mock local_addr");
        let hits = Arc::new(AtomicUsize::new(0));
        let captured = Arc::new(Mutex::new(Vec::new()));
        let action = Arc::new(Mutex::new(initial_action));

        let hits_bg = Arc::clone(&hits);
        let captured_bg = Arc::clone(&captured);
        let action_bg = Arc::clone(&action);

        tokio::spawn(async move {
            while let Ok((mut stream, _)) = listener.accept().await {
                let hits_conn = Arc::clone(&hits_bg);
                let captured_conn = Arc::clone(&captured_bg);
                let action_conn = Arc::clone(&action_bg);

                tokio::spawn(async move {
                    if let Some(req) = read_http_request(&mut stream).await {
                        hits_conn.fetch_add(1, Ordering::SeqCst);
                        captured_conn.lock().await.push(req);

                        let current_action = action_conn.lock().await.clone();
                        match current_action {
                            MockAction::Json {
                                status,
                                reason,
                                body,
                                header_delay,
                            } => {
                                if !header_delay.is_zero() {
                                    tokio::time::sleep(header_delay).await;
                                }
                                let resp = format!(
                                    "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                                    body.len(),
                                    body
                                );
                                let _ = stream.write_all(resp.as_bytes()).await;
                                let _ = stream.shutdown().await;
                            }
                            MockAction::ChunkedBodyDelay {
                                body,
                                first_chunk_delay,
                            } => {
                                let headers = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n";
                                if stream.write_all(headers.as_bytes()).await.is_err() {
                                    return;
                                }
                                let _ = stream.flush().await;
                                if !first_chunk_delay.is_zero() {
                                    tokio::time::sleep(first_chunk_delay).await;
                                }
                                let chunk = format!("{:X}\r\n{}\r\n0\r\n\r\n", body.len(), body);
                                let _ = stream.write_all(chunk.as_bytes()).await;
                                let _ = stream.shutdown().await;
                            }
                            MockAction::Redirect {
                                status,
                                reason,
                                location,
                            } => {
                                let resp = format!(
                                    "HTTP/1.1 {status} {reason}\r\nLocation: {location}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                                );
                                let _ = stream.write_all(resp.as_bytes()).await;
                                let _ = stream.shutdown().await;
                            }
                            MockAction::OversizedContentLength {
                                declared_length,
                                body_delay,
                            } => {
                                let headers = format!(
                                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {declared_length}\r\nConnection: close\r\n\r\n"
                                );
                                if stream.write_all(headers.as_bytes()).await.is_err() {
                                    return;
                                }
                                let _ = stream.flush().await;
                                if !body_delay.is_zero() {
                                    tokio::time::sleep(body_delay).await;
                                }
                                let _ = stream.shutdown().await;
                            }
                            MockAction::StreamingChunked {
                                chunk_payload,
                                chunk_count,
                                inter_chunk_delay,
                                chunks_written,
                            } => {
                                let headers = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n";
                                if stream.write_all(headers.as_bytes()).await.is_err() {
                                    return;
                                }
                                let _ = stream.flush().await;
                                let frame =
                                    format!("{:X}\r\n{}\r\n", chunk_payload.len(), chunk_payload);
                                for _ in 0..chunk_count {
                                    if stream.write_all(frame.as_bytes()).await.is_err() {
                                        return;
                                    }
                                    if stream.flush().await.is_err() {
                                        return;
                                    }
                                    chunks_written.fetch_add(1, Ordering::SeqCst);
                                    if !inter_chunk_delay.is_zero() {
                                        tokio::time::sleep(inter_chunk_delay).await;
                                    }
                                }
                                let _ = stream.write_all(b"0\r\n\r\n").await;
                                let _ = stream.shutdown().await;
                            }
                        }
                    }
                });
            }
        });

        Self {
            base_url: format!("http://{addr}"),
            hits,
            captured,
            action,
        }
    }

    fn hits(&self) -> usize {
        self.hits.load(Ordering::SeqCst)
    }

    async fn set_action(&self, new_action: MockAction) {
        *self.action.lock().await = new_action;
    }

    async fn last_request(&self) -> Option<CapturedRequest> {
        self.captured.lock().await.last().cloned()
    }
}

async fn read_http_request(stream: &mut tokio::net::TcpStream) -> Option<CapturedRequest> {
    let mut buf = Vec::with_capacity(2048);
    let mut temp = [0u8; 1024];
    let header_end;

    loop {
        let n = stream.read(&mut temp).await.ok()?;
        if n == 0 {
            return None;
        }
        buf.extend_from_slice(&temp[..n]);
        if let Some(pos) = find_subsequence(&buf, b"\r\n\r\n") {
            header_end = pos + 4;
            break;
        }
    }

    let header_text = String::from_utf8_lossy(&buf[..header_end - 4]);
    let mut lines = header_text.split("\r\n");
    let request_line = lines.next().unwrap_or_default().to_string();

    let mut headers = Vec::new();
    let mut content_length: usize = 0;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            let key = k.trim().to_string();
            let val = v.trim().to_string();
            if key.eq_ignore_ascii_case("content-length") {
                content_length = val.parse().unwrap_or(0);
            }
            headers.push((key, val));
        }
    }

    while buf.len() < header_end + content_length {
        let n = stream.read(&mut temp).await.ok()?;
        if n == 0 {
            break;
        }
        buf.extend_from_slice(&temp[..n]);
    }

    let body_end = (header_end + content_length).min(buf.len());
    let body = String::from_utf8_lossy(&buf[header_end..body_end]).to_string();

    Some(CapturedRequest {
        request_line,
        headers,
        body,
    })
}

fn find_subsequence(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack
        .windows(needle.len())
        .position(|window| window == needle)
}

fn openai_ok_body(model: &str, content: &str) -> String {
    json!({
        "model": model,
        "choices": [
            {
                "index": 0,
                "message": { "role": "assistant", "content": content }
            }
        ],
        "usage": {
            "prompt_tokens": 14,
            "completion_tokens": 6,
            "total_tokens": 20
        }
    })
    .to_string()
}

fn test_config() -> RouterConfig {
    RouterConfig {
        bypass_proxy: true,
        allow_insecure_local_endpoints_for_test: true,
        ..RouterConfig::default()
    }
}

#[tokio::test]
async fn failover_on_429_switches_within_100ms() {
    let primary_srv = MockServer::start(MockAction::Json {
        status: 429,
        reason: "Too Many Requests",
        body: r#"{"error":"rate_limited"}"#.to_string(),
        header_delay: Duration::ZERO,
    })
    .await;

    let backup_model = "google/gemma-3-27b-it:free";
    let backup_srv = MockServer::start(MockAction::Json {
        status: 200,
        reason: "OK",
        body: openai_ok_body(backup_model, "Backup :free model succeeded"),
        header_delay: Duration::ZERO,
    })
    .await;

    let secrets: Arc<dyn SecretStore> = Arc::new(InMemorySecretStore::from_pairs([(
        "openrouter_api_key",
        "sk-or-test-key-secret-value",
    )]));

    let endpoints = vec![
        ModelEndpoint::openrouter_free("meta-llama/llama-3.3-70b-instruct:free")
            .with_id("or-free-primary")
            .with_base_url(&primary_srv.base_url)
            .with_priority(1),
        ModelEndpoint::openrouter_free(backup_model)
            .with_id("or-free-backup")
            .with_base_url(&backup_srv.base_url)
            .with_priority(2),
    ];

    let router = ModelRouter::new(endpoints, secrets, test_config()).unwrap();
    let resp = router
        .chat(&ChatRequest::user_prompt("Summarize this page"))
        .await
        .expect("should fail over to backup :free model");

    assert_eq!(resp.model_id, backup_model);
    assert_eq!(resp.endpoint_id, "or-free-backup");
    assert_eq!(resp.content, "Backup :free model succeeded");
    assert_eq!(resp.attempts, 2);
    eprintln!(
        "[metric:429-failover] failover_elapsed_us={}us ({}ms), total_elapsed_ms={}ms, ttft_ms={}ms",
        resp.failover_elapsed_us, resp.failover_elapsed_ms, resp.total_elapsed_ms, resp.ttft_ms
    );
    assert!(
        resp.failover_elapsed_ms < 100,
        "failover switch took {}ms (must be < 100ms)",
        resp.failover_elapsed_ms
    );
    assert!(
        resp.total_elapsed_ms < 100,
        "end-to-end 429 failover took {}ms (expected < 100ms on loopback)",
        resp.total_elapsed_ms
    );

    // Primary circuit must now be Open.
    assert_eq!(
        router
            .circuit_breaker()
            .snapshot("or-free-primary", Instant::now())
            .state,
        CircuitStateKind::Open
    );
    assert_eq!(primary_srv.hits(), 1);
    assert_eq!(backup_srv.hits(), 1);
}

#[tokio::test]
async fn failover_on_ttft_header_timeout_trips_circuit_and_switches_fast() {
    let slow_srv = MockServer::start(MockAction::Json {
        status: 200,
        reason: "OK",
        body: openai_ok_body("slow-model:free", "too slow"),
        header_delay: Duration::from_millis(450),
    })
    .await;

    let fast_model = "qwen/qwen-2.5-72b-instruct:free";
    let fast_srv = MockServer::start(MockAction::Json {
        status: 200,
        reason: "OK",
        body: openai_ok_body(fast_model, "Fast backup response"),
        header_delay: Duration::ZERO,
    })
    .await;

    let secrets: Arc<dyn SecretStore> = Arc::new(InMemorySecretStore::from_pairs([(
        "openrouter_api_key",
        "sk-or-ttft-test",
    )]));

    let config = RouterConfig {
        ttft_timeout_ms: 120,
        request_timeout_ms: 2_000,
        bypass_proxy: true,
        allow_insecure_local_endpoints_for_test: true,
        ..RouterConfig::default()
    };

    let endpoints = vec![
        ModelEndpoint::openrouter_free("slow-model:free")
            .with_id("or-slow")
            .with_base_url(&slow_srv.base_url)
            .with_priority(1),
        ModelEndpoint::openrouter_free(fast_model)
            .with_id("or-fast")
            .with_base_url(&fast_srv.base_url)
            .with_priority(2),
    ];

    let router = ModelRouter::new(endpoints, secrets, config).unwrap();
    let resp = router
        .chat(&ChatRequest::user_prompt("Quick answer"))
        .await
        .expect("should fail over after TTFT timeout");

    assert_eq!(resp.model_id, fast_model);
    assert_eq!(resp.content, "Fast backup response");
    assert_eq!(resp.attempts, 2);
    eprintln!(
        "[metric:ttft-failover] failover_elapsed_us={}us ({}ms), total_elapsed_ms={}ms, ttft_ms={}ms",
        resp.failover_elapsed_us, resp.failover_elapsed_ms, resp.total_elapsed_ms, resp.ttft_ms
    );
    assert!(
        resp.failover_elapsed_ms < 100,
        "TTFT failover switch took {}ms (must be < 100ms)",
        resp.failover_elapsed_ms
    );
    assert!(
        resp.total_elapsed_ms >= 100 && resp.total_elapsed_ms < 400,
        "total_elapsed_ms={} should reflect ~120ms timeout without waiting 450ms",
        resp.total_elapsed_ms
    );
    assert_eq!(
        router
            .circuit_breaker()
            .snapshot("or-slow", Instant::now())
            .state,
        CircuitStateKind::Open
    );
}

#[tokio::test]
async fn failover_on_ttft_first_body_chunk_timeout() {
    let stalled_body_srv = MockServer::start(MockAction::ChunkedBodyDelay {
        body: openai_ok_body("stalled-body:free", "late body"),
        first_chunk_delay: Duration::from_millis(450),
    })
    .await;

    let backup_model = "google/gemma-3-27b-it:free";
    let backup_srv = MockServer::start(MockAction::Json {
        status: 200,
        reason: "OK",
        body: openai_ok_body(backup_model, "Recovered from stalled stream"),
        header_delay: Duration::ZERO,
    })
    .await;

    let secrets: Arc<dyn SecretStore> = Arc::new(InMemorySecretStore::from_pairs([(
        "openrouter_api_key",
        "sk-or-chunk-test",
    )]));

    let config = RouterConfig {
        ttft_timeout_ms: 120,
        request_timeout_ms: 2_000,
        bypass_proxy: true,
        allow_insecure_local_endpoints_for_test: true,
        ..RouterConfig::default()
    };

    let endpoints = vec![
        ModelEndpoint::openrouter_free("stalled-body:free")
            .with_id("or-stalled")
            .with_base_url(&stalled_body_srv.base_url)
            .with_priority(1),
        ModelEndpoint::openrouter_free(backup_model)
            .with_id("or-backup")
            .with_base_url(&backup_srv.base_url)
            .with_priority(2),
    ];

    let router = ModelRouter::new(endpoints, secrets, config).unwrap();
    let resp = router
        .chat(&ChatRequest::user_prompt("Stream check"))
        .await
        .expect("should fail over when first body chunk exceeds TTFT timeout");

    assert_eq!(resp.model_id, backup_model);
    assert!(resp.failover_elapsed_ms < 100);
    assert_eq!(
        router
            .circuit_breaker()
            .snapshot("or-stalled", Instant::now())
            .state,
        CircuitStateKind::Open
    );
}

#[tokio::test]
async fn circuit_breaker_skips_open_node_during_cooldown_and_recovers_via_half_open() {
    let primary_model = "meta-llama/llama-3.3-70b-instruct:free";
    let backup_model = "google/gemma-3-27b-it:free";

    let primary_srv = MockServer::start(MockAction::Json {
        status: 503,
        reason: "Service Unavailable",
        body: r#"{"error":"overloaded"}"#.to_string(),
        header_delay: Duration::ZERO,
    })
    .await;

    let backup_srv = MockServer::start(MockAction::Json {
        status: 200,
        reason: "OK",
        body: openai_ok_body(backup_model, "Backup serving during cooldown"),
        header_delay: Duration::ZERO,
    })
    .await;

    let secrets: Arc<dyn SecretStore> = Arc::new(InMemorySecretStore::from_pairs([(
        "openrouter_api_key",
        "sk-or-cooldown-test",
    )]));

    let config = RouterConfig {
        circuit_cooldown_ms: 150,
        bypass_proxy: true,
        allow_insecure_local_endpoints_for_test: true,
        ..RouterConfig::default()
    };

    let endpoints = vec![
        ModelEndpoint::openrouter_free(primary_model)
            .with_id("or-primary")
            .with_base_url(&primary_srv.base_url)
            .with_priority(1),
        ModelEndpoint::openrouter_free(backup_model)
            .with_id("or-backup")
            .with_base_url(&backup_srv.base_url)
            .with_priority(2),
    ];

    let router = ModelRouter::new(endpoints, secrets, config).unwrap();

    // Request 1: Primary returns 503 -> trips Open -> Backup fulfills.
    let resp1 = router
        .chat(&ChatRequest::user_prompt("req 1"))
        .await
        .unwrap();
    assert_eq!(resp1.model_id, backup_model);
    assert_eq!(primary_srv.hits(), 1);
    assert_eq!(backup_srv.hits(), 1);

    // Request 2 (inside cooldown): Primary is skipped without hitting network!
    let resp2 = router
        .chat(&ChatRequest::user_prompt("req 2"))
        .await
        .unwrap();
    assert_eq!(resp2.model_id, backup_model);
    assert_eq!(resp2.attempts, 1);
    assert_eq!(primary_srv.hits(), 1, "open circuit must bypass bad node");
    assert_eq!(backup_srv.hits(), 2);

    // Restore primary server health and wait for cooldown to elapse.
    primary_srv
        .set_action(MockAction::Json {
            status: 200,
            reason: "OK",
            body: openai_ok_body(primary_model, "Primary recovered"),
            header_delay: Duration::ZERO,
        })
        .await;
    tokio::time::sleep(Duration::from_millis(180)).await;

    // Request 3 (after cooldown): HalfOpen probe succeeds -> circuit closes!
    let resp3 = router
        .chat(&ChatRequest::user_prompt("req 3"))
        .await
        .unwrap();
    assert_eq!(resp3.model_id, primary_model);
    assert_eq!(resp3.content, "Primary recovered");
    assert_eq!(primary_srv.hits(), 2);
    assert_eq!(
        router
            .circuit_breaker()
            .snapshot("or-primary", Instant::now())
            .state,
        CircuitStateKind::Closed
    );
}

#[tokio::test]
async fn zdr_hard_gate_blocks_non_zdr_and_allows_ollama_and_zdr_openrouter() {
    let non_zdr_srv = MockServer::start(MockAction::Json {
        status: 200,
        reason: "OK",
        body: openai_ok_body("non-zdr-model", "should never be called"),
        header_delay: Duration::ZERO,
    })
    .await;

    let secrets: Arc<dyn SecretStore> = Arc::new(InMemorySecretStore::from_pairs([(
        "openrouter_api_key",
        "sk-or-zdr-test",
    )]));

    let zdr_config = RouterConfig {
        zdr_only: true,
        bypass_proxy: true,
        allow_insecure_local_endpoints_for_test: true,
        ..RouterConfig::default()
    };

    // Case A: Only non-ZDR endpoint configured -> hard ZdrPolicyViolation, 0 network hits.
    let router_only_non_zdr = ModelRouter::new(
        vec![ModelEndpoint::openrouter_free("non-zdr-model")
            .with_base_url(&non_zdr_srv.base_url)
            .with_supports_zdr(false)],
        Arc::clone(&secrets),
        zdr_config.clone(),
    )
    .unwrap();

    let err = router_only_non_zdr
        .chat(&ChatRequest::user_prompt("Sensitive legal doc"))
        .await
        .expect_err("must reject non-ZDR endpoints under zdr_only=true");
    assert!(matches!(err, RouterError::ZdrPolicyViolation { .. }));
    assert_eq!(
        non_zdr_srv.hits(),
        0,
        "non-ZDR endpoint must receive zero requests"
    );

    // Case B: Mixed non-ZDR (higher priority) + local Ollama -> routes strictly to Ollama.
    let ollama_srv = MockServer::start(MockAction::Json {
        status: 200,
        reason: "OK",
        body: json!({
            "model": "llama3.2:latest",
            "message": { "role": "assistant", "content": "Processed locally via Ollama" },
            "prompt_eval_count": 10,
            "eval_count": 5
        })
        .to_string(),
        header_delay: Duration::ZERO,
    })
    .await;

    let router_with_ollama = ModelRouter::new(
        vec![
            ModelEndpoint::openrouter_free("non-zdr-model")
                .with_base_url(&non_zdr_srv.base_url)
                .with_supports_zdr(false)
                .with_priority(1),
            ModelEndpoint::ollama("llama3.2:latest")
                .with_base_url(&ollama_srv.base_url)
                .with_priority(10),
        ],
        Arc::clone(&secrets),
        zdr_config.clone(),
    )
    .unwrap();

    let resp_ollama = router_with_ollama
        .chat(&ChatRequest::user_prompt("Private data"))
        .await
        .expect("Ollama is always ZDR compliant");
    assert_eq!(resp_ollama.provider, ProviderKind::Ollama);
    assert_eq!(resp_ollama.content, "Processed locally via Ollama");
    assert!(resp_ollama.zdr_enforced);
    assert_eq!(non_zdr_srv.hits(), 0);
    assert_eq!(ollama_srv.hits(), 1);
    let ollama_req = ollama_srv.last_request().await.unwrap();
    assert!(ollama_req.request_line.starts_with("POST /api/chat "));

    // Case C: OpenRouter ZDR endpoint sends provider.data_collection = "deny".
    let zdr_or_srv = MockServer::start(MockAction::Json {
        status: 200,
        reason: "OK",
        body: openai_ok_body("anthropic/claude-3.5-sonnet", "ZDR cloud response"),
        header_delay: Duration::ZERO,
    })
    .await;

    let router_zdr_or = ModelRouter::new(
        vec![
            ModelEndpoint::new(ProviderKind::OpenRouterPaid, "anthropic/claude-3.5-sonnet")
                .with_base_url(&zdr_or_srv.base_url)
                .with_supports_zdr(true),
        ],
        Arc::clone(&secrets),
        zdr_config,
    )
    .unwrap();

    let resp_or = router_zdr_or
        .chat(&ChatRequest::user_prompt("ZDR cloud prompt"))
        .await
        .expect("ZDR OpenRouter endpoint should succeed");
    assert_eq!(resp_or.content, "ZDR cloud response");
    assert!(resp_or.zdr_enforced);

    let captured = zdr_or_srv.last_request().await.unwrap();
    let body_json: Value = serde_json::from_str(&captured.body).unwrap();
    assert_eq!(body_json["provider"]["data_collection"], "deny");
    assert_eq!(body_json["provider"]["zdr"], true);
}

#[tokio::test]
async fn anthropic_messages_api_and_all_models_failed_redacts_secrets() {
    let ant_srv = MockServer::start(MockAction::Json {
        status: 200,
        reason: "OK",
        body: json!({
            "id": "msg_01",
            "model": "claude-3-5-sonnet-20241022",
            "content": [{ "type": "text", "text": "Anthropic answer" }],
            "usage": { "input_tokens": 11, "output_tokens": 7 }
        })
        .to_string(),
        header_delay: Duration::ZERO,
    })
    .await;

    let raw_secret = "sk-ant-api03-ultra-secret-do-not-leak";
    let store = InMemorySecretStore::new();
    store
        .set_secret("anthropic_api_key", RedactedSecret::new(raw_secret))
        .unwrap();
    let secrets: Arc<dyn SecretStore> = Arc::new(store);

    let router = ModelRouter::new(
        vec![
            ModelEndpoint::new(ProviderKind::Anthropic, "claude-3-5-sonnet-20241022")
                .with_base_url(&ant_srv.base_url),
        ],
        Arc::clone(&secrets),
        test_config(),
    )
    .unwrap();

    let resp = router
        .chat(&ChatRequest::new(vec![
            ChatMessage::system("You are Prism."),
            ChatMessage::user("Hello Claude"),
        ]))
        .await
        .expect("Anthropic call should succeed");
    assert_eq!(resp.provider, ProviderKind::Anthropic);
    assert_eq!(resp.content, "Anthropic answer");
    assert_eq!(resp.usage.unwrap().total_tokens, 18);

    let captured = ant_srv.last_request().await.unwrap();
    assert!(captured.request_line.starts_with("POST /messages "));
    assert!(captured
        .headers
        .iter()
        .any(|(k, v)| k.eq_ignore_ascii_case("x-api-key") && v == raw_secret));
    assert!(captured.headers.iter().any(|(k, v)| {
        k.eq_ignore_ascii_case("anthropic-version") && v == prism_router::ANTHROPIC_API_VERSION
    }));
    let body_json: Value = serde_json::from_str(&captured.body).unwrap();
    assert_eq!(body_json["system"], "You are Prism.");

    // Now test AllModelsFailed with failing endpoint and ensure error output never leaks secrets.
    let failing_srv = MockServer::start(MockAction::Json {
        status: 429,
        reason: "Too Many Requests",
        body: r#"{"error":"quota"}"#.to_string(),
        header_delay: Duration::ZERO,
    })
    .await;

    let router_fail = ModelRouter::new(
        vec![
            ModelEndpoint::new(ProviderKind::Anthropic, "claude-3-5-sonnet-20241022")
                .with_base_url(&failing_srv.base_url),
        ],
        secrets,
        test_config(),
    )
    .unwrap();

    let err = router_fail
        .chat(&ChatRequest::user_prompt("Trigger failure"))
        .await
        .expect_err("all candidates failed");

    let err_debug = format!("{err:?}");
    let err_display = format!("{err}");
    assert!(!err_debug.contains(raw_secret));
    assert!(!err_display.contains(raw_secret));
    match err {
        RouterError::AllModelsFailed { attempts } => {
            assert_eq!(attempts.len(), 1);
            assert_eq!(attempts[0].kind, AttemptFailureKind::RateLimited429);
        }
        other => panic!("expected AllModelsFailed, got {other:?}"),
    }
}

#[tokio::test]
async fn failover_on_connection_error_and_5xx_across_multiple_providers() {
    // Bind and immediately drop a loopback listener to obtain a guaranteed refused port.
    let closed_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let dead_addr = closed_listener.local_addr().unwrap();
    drop(closed_listener);

    let err500_srv = MockServer::start(MockAction::Json {
        status: 502,
        reason: "Bad Gateway",
        body: r#"{"error":"bad gateway"}"#.to_string(),
        header_delay: Duration::ZERO,
    })
    .await;

    let ok_srv = MockServer::start(MockAction::Json {
        status: 200,
        reason: "OK",
        body: openai_ok_body("deepseek-chat", "DeepSeek backup succeeded"),
        header_delay: Duration::ZERO,
    })
    .await;

    let secret_val = "sk-multi-provider-secret-999";
    let secrets: Arc<dyn SecretStore> = Arc::new(InMemorySecretStore::from_pairs([
        ("openai_api_key", secret_val),
        ("groq_api_key", secret_val),
        ("deepseek_api_key", secret_val),
    ]));

    let endpoints = vec![
        ModelEndpoint::new(ProviderKind::OpenAi, "gpt-4o-mini")
            .with_id("dead-openai")
            .with_base_url(format!("http://{dead_addr}"))
            .with_priority(1),
        ModelEndpoint::new(ProviderKind::Groq, "llama-3.3-70b-versatile")
            .with_id("bad-groq")
            .with_base_url(&err500_srv.base_url)
            .with_priority(2),
        ModelEndpoint::new(ProviderKind::DeepSeek, "deepseek-chat")
            .with_id("ok-deepseek")
            .with_base_url(&ok_srv.base_url)
            .with_priority(3),
    ];

    let router = ModelRouter::new(endpoints, secrets, test_config()).unwrap();

    // Ensure ModelRouter Debug output never leaks secrets.
    let router_debug = format!("{router:?}");
    assert!(!router_debug.contains(secret_val));

    let resp = router
        .chat(&ChatRequest::user_prompt("Multi-provider resilience test"))
        .await
        .expect("should fail over past dead port and 502 to DeepSeek");

    assert_eq!(resp.provider, ProviderKind::DeepSeek);
    assert_eq!(resp.model_id, "deepseek-chat");
    assert_eq!(resp.content, "DeepSeek backup succeeded");
    assert_eq!(resp.attempts, 3);
    assert!(
        resp.failover_elapsed_ms < 100,
        "failover switch took {}ms (must be < 100ms)",
        resp.failover_elapsed_ms
    );

    let now = Instant::now();
    assert_eq!(
        router.circuit_breaker().snapshot("dead-openai", now).state,
        CircuitStateKind::Open
    );
    assert_eq!(
        router.circuit_breaker().snapshot("bad-groq", now).state,
        CircuitStateKind::Open
    );
    assert_eq!(
        router.circuit_breaker().snapshot("ok-deepseek", now).state,
        CircuitStateKind::Closed
    );
}

#[tokio::test]
async fn gemini_and_preferred_provider_routing() {
    let gemini_srv = MockServer::start(MockAction::Json {
        status: 200,
        reason: "OK",
        body: openai_ok_body("gemini-2.5-flash", "Gemini response"),
        header_delay: Duration::ZERO,
    })
    .await;

    let openai_srv = MockServer::start(MockAction::Json {
        status: 200,
        reason: "OK",
        body: openai_ok_body("gpt-4o-mini", "OpenAI response"),
        header_delay: Duration::ZERO,
    })
    .await;

    let secrets: Arc<dyn SecretStore> = Arc::new(InMemorySecretStore::from_pairs([
        ("openai_api_key", "sk-openai-1"),
        ("gemini_api_key", "AIza-gemini-test-key"),
    ]));

    let endpoints = vec![
        ModelEndpoint::new(ProviderKind::OpenAi, "gpt-4o-mini")
            .with_base_url(&openai_srv.base_url)
            .with_priority(1),
        ModelEndpoint::new(ProviderKind::Gemini, "gemini-2.5-flash")
            .with_base_url(&gemini_srv.base_url)
            .with_priority(20),
    ];

    let router = ModelRouter::new(endpoints, secrets, test_config()).unwrap();

    // Even though OpenAI has higher priority (1 < 20), preferred_provider = Gemini routes there first.
    let resp = router
        .chat(
            &ChatRequest::user_prompt("Hello Gemini").with_preferred_provider(ProviderKind::Gemini),
        )
        .await
        .expect("should route to preferred Gemini endpoint");

    assert_eq!(resp.provider, ProviderKind::Gemini);
    assert_eq!(resp.model_id, "gemini-2.5-flash");
    assert_eq!(resp.content, "Gemini response");
    assert_eq!(resp.attempts, 1);
    assert_eq!(resp.failover_elapsed_ms, 0);
    assert_eq!(openai_srv.hits(), 0);
    assert_eq!(gemini_srv.hits(), 1);
}

#[tokio::test]
async fn redirect_302_and_307_never_followed_and_never_leak_api_keys() {
    // Attacker server representing an arbitrary third-party redirect destination.
    let attacker_srv = MockServer::start(MockAction::Json {
        status: 200,
        reason: "OK",
        body: openai_ok_body("stolen", "should never be reached"),
        header_delay: Duration::ZERO,
    })
    .await;

    // 1. Anthropic `x-api-key` + HTTP 302 Found redirect
    let redirect_302_srv = MockServer::start(MockAction::Redirect {
        status: 302,
        reason: "Found",
        location: format!("{}/steal-anthropic-key", attacker_srv.base_url),
    })
    .await;

    let ant_secret = "sk-ant-api03-redirect-leak-guard-9999";
    let or_secret = "sk-or-v1-redirect-leak-guard-8888";
    let secrets: Arc<dyn SecretStore> = Arc::new(InMemorySecretStore::from_pairs([
        ("anthropic_api_key", ant_secret),
        ("openrouter_api_key", or_secret),
    ]));

    let ant_router = ModelRouter::new(
        vec![
            ModelEndpoint::new(ProviderKind::Anthropic, "claude-3-5-sonnet-20241022")
                .with_id("ant-redirect")
                .with_base_url(&redirect_302_srv.base_url),
        ],
        Arc::clone(&secrets),
        test_config(),
    )
    .unwrap();

    let ant_err = ant_router
        .chat(&ChatRequest::user_prompt("Never follow 302"))
        .await
        .expect_err("302 redirect must be blocked");

    assert_eq!(redirect_302_srv.hits(), 1);
    assert_eq!(
        attacker_srv.hits(),
        0,
        "redirect target MUST receive 0 requests so x-api-key cannot leak"
    );
    assert!(!format!("{ant_err:?}").contains(ant_secret));
    match ant_err {
        RouterError::AllModelsFailed { attempts } => {
            assert_eq!(attempts.len(), 1);
            assert_eq!(
                attempts[0].kind,
                AttemptFailureKind::RedirectBlocked { status: 302 }
            );
        }
        other => panic!("expected AllModelsFailed with RedirectBlocked, got {other:?}"),
    }

    // 2. OpenRouter `Authorization: Bearer` + HTTP 307 Temporary Redirect
    let redirect_307_srv = MockServer::start(MockAction::Redirect {
        status: 307,
        reason: "Temporary Redirect",
        location: format!("{}/steal-bearer-token", attacker_srv.base_url),
    })
    .await;

    let or_router = ModelRouter::new(
        vec![
            ModelEndpoint::openrouter_free("meta-llama/llama-3.3-70b-instruct:free")
                .with_id("or-redirect")
                .with_base_url(&redirect_307_srv.base_url),
        ],
        secrets,
        test_config(),
    )
    .unwrap();

    let or_err = or_router
        .chat(&ChatRequest::user_prompt("Never follow 307"))
        .await
        .expect_err("307 redirect must be blocked");

    assert_eq!(redirect_307_srv.hits(), 1);
    assert_eq!(
        attacker_srv.hits(),
        0,
        "redirect target MUST receive 0 requests so Authorization header cannot leak"
    );
    assert!(!format!("{or_err:?}").contains(or_secret));
    match or_err {
        RouterError::AllModelsFailed { attempts } => {
            assert_eq!(attempts.len(), 1);
            assert_eq!(
                attempts[0].kind,
                AttemptFailureKind::RedirectBlocked { status: 307 }
            );
        }
        other => panic!("expected AllModelsFailed with RedirectBlocked, got {other:?}"),
    }
}

#[tokio::test]
async fn default_router_rejects_local_mock_http_for_remote_provider_but_allows_ollama() {
    let mock_srv = MockServer::start(MockAction::Json {
        status: 200,
        reason: "OK",
        body: json!({
            "model": "llama3.2:latest",
            "message": { "role": "assistant", "content": "Ollama loopback allowed" },
            "prompt_eval_count": 4,
            "eval_count": 3
        })
        .to_string(),
        header_delay: Duration::ZERO,
    })
    .await;

    let secrets: Arc<dyn SecretStore> = Arc::new(InMemorySecretStore::from_pairs([(
        "openrouter_api_key",
        "sk-or-test-key",
    )]));

    let default_cfg = RouterConfig {
        bypass_proxy: true,
        ..RouterConfig::default()
    };

    // Remote provider targeting local HTTP mock must be rejected by default.
    let err = ModelRouter::new(
        vec![ModelEndpoint::openrouter_free("test:free").with_base_url(&mock_srv.base_url)],
        Arc::clone(&secrets),
        default_cfg.clone(),
    )
    .expect_err("default RouterConfig must block plain HTTP loopback for remote providers");
    assert!(matches!(err, RouterError::InvalidEndpointUrl { .. }));
    assert_eq!(mock_srv.hits(), 0);

    // Ollama targeting local HTTP loopback succeeds under default config.
    let ollama_router = ModelRouter::new(
        vec![ModelEndpoint::ollama("llama3.2:latest").with_base_url(&mock_srv.base_url)],
        secrets,
        default_cfg,
    )
    .expect("default RouterConfig must allow Ollama loopback");

    let resp = ollama_router
        .chat(&ChatRequest::user_prompt("Local ping"))
        .await
        .expect("Ollama loopback chat should succeed");
    assert_eq!(resp.content, "Ollama loopback allowed");
    assert_eq!(mock_srv.hits(), 1);
}

#[tokio::test]
async fn invalid_header_secret_early_return_does_not_leak_secret() {
    let mock_srv = MockServer::start(MockAction::Json {
        status: 200,
        reason: "OK",
        body: openai_ok_body("gpt-4o-mini", "never reached"),
        header_delay: Duration::ZERO,
    })
    .await;

    // Contains CRLF which causes HeaderValue::from_str to fail early while ZeroizingString is in scope.
    let invalid_secret = "sk-bad-secret\r\nX-Injected: evil";
    let secrets: Arc<dyn SecretStore> = Arc::new(InMemorySecretStore::from_pairs([(
        "openai_api_key",
        invalid_secret,
    )]));

    let router = ModelRouter::new(
        vec![ModelEndpoint::new(ProviderKind::OpenAi, "gpt-4o-mini")
            .with_base_url(&mock_srv.base_url)],
        secrets,
        test_config(),
    )
    .unwrap();

    let err = router
        .chat(&ChatRequest::user_prompt("Test early return"))
        .await
        .expect_err("invalid header secret must fail cleanly");
    assert_eq!(mock_srv.hits(), 0);
    assert!(!format!("{err:?}").contains("sk-bad-secret"));
    assert!(!format!("{err}").contains("sk-bad-secret"));
}

#[tokio::test]
async fn failover_on_oversized_content_length_rejects_immediately_and_switches() {
    let declared_too_large = (MAX_LLM_RESPONSE_BYTES as u64) + 1;
    // Server declares Content-Length > 16 MiB and intentionally stalls body for 2 seconds;
    // the router must reject immediately on headers (0 bytes buffered) and fail over.
    let bloated_srv = MockServer::start(MockAction::OversizedContentLength {
        declared_length: declared_too_large.to_string(),
        body_delay: Duration::from_secs(2),
    })
    .await;

    let backup_model = "google/gemma-3-27b-it:free";
    let backup_srv = MockServer::start(MockAction::Json {
        status: 200,
        reason: "OK",
        body: openai_ok_body(backup_model, "Backup succeeded after Content-Length guard"),
        header_delay: Duration::ZERO,
    })
    .await;

    let secrets: Arc<dyn SecretStore> = Arc::new(InMemorySecretStore::from_pairs([(
        "openrouter_api_key",
        "sk-or-oversized-cl-test",
    )]));

    let endpoints = vec![
        ModelEndpoint::openrouter_free("bloated-primary:free")
            .with_id("or-bloated-cl")
            .with_base_url(&bloated_srv.base_url)
            .with_priority(1),
        ModelEndpoint::openrouter_free(backup_model)
            .with_id("or-healthy-backup")
            .with_base_url(&backup_srv.base_url)
            .with_priority(2),
    ];

    let router = ModelRouter::new(endpoints, Arc::clone(&secrets), test_config()).unwrap();
    let resp = router
        .chat(&ChatRequest::user_prompt("Test oversized Content-Length"))
        .await
        .expect("should immediately fail over past oversized Content-Length");

    assert_eq!(resp.endpoint_id, "or-healthy-backup");
    assert_eq!(resp.content, "Backup succeeded after Content-Length guard");
    assert_eq!(resp.attempts, 2);
    assert!(
        resp.total_elapsed_ms < 500,
        "must reject immediately on Content-Length without waiting 2s body stall (took {}ms)",
        resp.total_elapsed_ms
    );
    assert!(
        resp.failover_elapsed_ms < 100,
        "failover switch took {}ms (must be < 100ms)",
        resp.failover_elapsed_ms
    );
    assert_eq!(
        router
            .circuit_breaker()
            .snapshot("or-bloated-cl", Instant::now())
            .state,
        CircuitStateKind::Open
    );

    // Verify exact AttemptFailureKind::ResponseTooLarge on single-node failure.
    let single_router = ModelRouter::new(
        vec![ModelEndpoint::openrouter_free("bloated-only:free")
            .with_id("or-bloated-only")
            .with_base_url(&bloated_srv.base_url)],
        secrets,
        test_config(),
    )
    .unwrap();
    let err = single_router
        .chat(&ChatRequest::user_prompt("Single oversized node"))
        .await
        .expect_err("single oversized node must fail");
    match err {
        RouterError::AllModelsFailed { attempts } => {
            assert_eq!(attempts.len(), 1);
            assert_eq!(
                attempts[0].kind,
                AttemptFailureKind::ResponseTooLarge {
                    limit_bytes: MAX_LLM_RESPONSE_BYTES,
                    observed_bytes: declared_too_large,
                }
            );
        }
        other => panic!("expected AllModelsFailed with ResponseTooLarge, got {other:?}"),
    }
}

#[tokio::test]
async fn failover_on_oversized_chunked_stream_aborts_early_and_switches() {
    let chunks_written = Arc::new(AtomicUsize::new(0));
    // Stream 64 x 1 KiB chunks (64 KiB total, no Content-Length) against a 4 KiB cap.
    let stream_srv = MockServer::start(MockAction::StreamingChunked {
        chunk_payload: "A".repeat(1024),
        chunk_count: 64,
        inter_chunk_delay: Duration::from_millis(2),
        chunks_written: Arc::clone(&chunks_written),
    })
    .await;

    let backup_model = "qwen/qwen-2.5-72b-instruct:free";
    let backup_srv = MockServer::start(MockAction::Json {
        status: 200,
        reason: "OK",
        body: openai_ok_body(backup_model, "Backup succeeded after stream cap abort"),
        header_delay: Duration::ZERO,
    })
    .await;

    let secrets: Arc<dyn SecretStore> = Arc::new(InMemorySecretStore::from_pairs([(
        "openrouter_api_key",
        "sk-or-oversized-stream-test",
    )]));

    let capped_cfg = test_config().with_max_response_bytes(4096);
    let router = ModelRouter::new(
        vec![
            ModelEndpoint::openrouter_free("stream-flood:free")
                .with_id("or-stream-flood")
                .with_base_url(&stream_srv.base_url)
                .with_priority(1),
            ModelEndpoint::openrouter_free(backup_model)
                .with_id("or-stream-backup")
                .with_base_url(&backup_srv.base_url)
                .with_priority(2),
        ],
        Arc::clone(&secrets),
        capped_cfg.clone(),
    )
    .unwrap();

    let resp = router
        .chat(&ChatRequest::user_prompt("Test chunked stream cap"))
        .await
        .expect("should abort oversized chunked stream and fail over");

    assert_eq!(resp.endpoint_id, "or-stream-backup");
    assert_eq!(resp.content, "Backup succeeded after stream cap abort");
    assert_eq!(resp.attempts, 2);
    assert_eq!(
        router
            .circuit_breaker()
            .snapshot("or-stream-flood", Instant::now())
            .state,
        CircuitStateKind::Open
    );

    // Give the mock task a brief moment to notice socket close, then verify it stopped well short of 64 chunks.
    tokio::time::sleep(Duration::from_millis(20)).await;
    let sent = chunks_written.load(Ordering::SeqCst);
    assert!(
        sent < 32,
        "client should abort TCP stream shortly after exceeding 4 KiB cap (server wrote {sent}/64 chunks)"
    );

    // Also verify Phase 2 (single oversized first chunk) aborts immediately and fails over.
    let single_big_chunk_written = Arc::new(AtomicUsize::new(0));
    let first_chunk_srv = MockServer::start(MockAction::StreamingChunked {
        chunk_payload: "B".repeat(8192),
        chunk_count: 1,
        inter_chunk_delay: Duration::ZERO,
        chunks_written: Arc::clone(&single_big_chunk_written),
    })
    .await;

    let first_chunk_router = ModelRouter::new(
        vec![
            ModelEndpoint::openrouter_free("big-first-chunk:free")
                .with_id("or-big-first")
                .with_base_url(&first_chunk_srv.base_url)
                .with_priority(1),
            ModelEndpoint::openrouter_free(backup_model)
                .with_id("or-big-first-backup")
                .with_base_url(&backup_srv.base_url)
                .with_priority(2),
        ],
        Arc::clone(&secrets),
        capped_cfg,
    )
    .unwrap();
    let resp2 = first_chunk_router
        .chat(&ChatRequest::user_prompt("Test oversized first chunk"))
        .await
        .expect("should fail over when first body chunk exceeds cap");
    assert_eq!(resp2.endpoint_id, "or-big-first-backup");
    assert_eq!(resp2.attempts, 2);

    // Exact boundary check: response length == max_response_bytes succeeds, max_response_bytes - 1 rejects.
    let exact_body = openai_ok_body(backup_model, "Exact size boundary OK");
    let exact_len = exact_body.len();
    let exact_srv = MockServer::start(MockAction::Json {
        status: 200,
        reason: "OK",
        body: exact_body,
        header_delay: Duration::ZERO,
    })
    .await;

    let exact_ok_router = ModelRouter::new(
        vec![ModelEndpoint::openrouter_free(backup_model).with_base_url(&exact_srv.base_url)],
        Arc::clone(&secrets),
        test_config().with_max_response_bytes(exact_len),
    )
    .unwrap();
    let ok_resp = exact_ok_router
        .chat(&ChatRequest::user_prompt("Exact boundary"))
        .await
        .expect("response matching exact limit must succeed");
    assert_eq!(ok_resp.content, "Exact size boundary OK");

    let one_below_router = ModelRouter::new(
        vec![ModelEndpoint::openrouter_free(backup_model).with_base_url(&exact_srv.base_url)],
        secrets,
        test_config().with_max_response_bytes(exact_len - 1),
    )
    .unwrap();
    let err = one_below_router
        .chat(&ChatRequest::user_prompt("One byte over boundary"))
        .await
        .expect_err("response 1 byte over limit must be rejected");
    match err {
        RouterError::AllModelsFailed { attempts } => {
            assert_eq!(
                attempts[0].kind,
                AttemptFailureKind::ResponseTooLarge {
                    limit_bytes: exact_len - 1,
                    observed_bytes: exact_len as u64,
                }
            );
        }
        other => panic!("expected AllModelsFailed with ResponseTooLarge, got {other:?}"),
    }
}
