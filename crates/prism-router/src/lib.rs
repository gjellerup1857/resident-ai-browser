//! `prism-router`: Multi-provider LLM router with OpenRouter `:free` sub-100ms
//! circuit-breaker failover, BYOK providers, local Ollama, ZDR hard gate, and
//! zero-plaintext secret boundary.

pub mod circuit_breaker;
pub mod provider;
pub mod router;
pub mod secret;
pub mod types;
pub mod zdr;

pub use circuit_breaker::{
    CircuitBreaker, CircuitBreakerConfig, CircuitDecision, CircuitSnapshot, CircuitStateKind,
    TripReason,
};
pub use provider::{
    is_ip_forbidden_for_remote, is_ip_strict_loopback, validate_endpoint_url, AuthHeader,
    ParsedProviderResponse, PreparedHttpRequest, ProviderAdapter, ANTHROPIC_API_VERSION,
    DEFAULT_ANTHROPIC_MAX_TOKENS,
};
pub use router::{
    is_free_pool_provider, ModelRouter, DEFAULT_OPENROUTER_FREE_MODELS, MAX_LLM_RESPONSE_BYTES,
};
pub use secret::{
    zeroize_bytes, zeroize_vec, InMemorySecretStore, RedactedSecret, SecretStore, SecretStoreError,
    ZeroizingString,
};
pub use types::{
    AttemptFailureKind, ChatMessage, ChatRequest, ChatResponse, ChatRole, EndpointAttemptError,
    ModelEndpoint, ProviderKind, RouterConfig, RouterError, TokenUsage,
    DEFAULT_CIRCUIT_COOLDOWN_MS, DEFAULT_OLLAMA_BASE_URL, DEFAULT_REQUEST_TIMEOUT_MS,
    DEFAULT_TTFT_TIMEOUT_MS,
};
pub use zdr::ZdrGate;

/// Returns the crate identifier.
pub fn crate_name() -> &'static str {
    "prism-router"
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, Instant};

    #[test]
    fn crate_sanity() {
        assert_eq!(crate_name(), "prism-router");
    }

    #[test]
    fn redacted_secret_never_leaks_in_debug_or_display() {
        let raw = "sk-or-v1-super-secret-token-987654321";
        let secret = RedactedSecret::new(raw);

        assert_eq!(format!("{secret:?}"), "[REDACTED]");
        assert_eq!(format!("{secret}"), "[REDACTED]");
        assert!(!format!("{secret:?}").contains(raw));
        assert!(!format!("{secret}").contains(raw));
        assert_eq!(secret.expose_secret(), raw);

        let store = InMemorySecretStore::from_pairs([("openrouter_api_key", raw)]);
        let store_debug = format!("{store:?}");
        assert!(store_debug.contains("[REDACTED]"));
        assert!(!store_debug.contains(raw));

        let endpoint = ModelEndpoint::openrouter_free("meta-llama/llama-3.3-70b-instruct:free");
        let req = ChatRequest::user_prompt("hello");
        let prepared = ProviderAdapter::build_request(
            &endpoint,
            &req,
            Some(secret.clone()),
            true,
            &RouterConfig::default(),
        );
        let prepared_debug = format!("{prepared:?}");
        assert!(prepared_debug.contains("[REDACTED]"));
        assert!(!prepared_debug.contains(raw));

        // Verify tracing subscriber fields also never capture raw secret text.
        struct CapturingSubscriber(std::sync::Arc<std::sync::Mutex<Vec<String>>>);
        struct FieldRecorder<'a>(&'a mut Vec<String>);
        impl tracing::field::Visit for FieldRecorder<'_> {
            fn record_debug(&mut self, field: &tracing::field::Field, value: &dyn std::fmt::Debug) {
                self.0.push(format!("{}={value:?}", field.name()));
            }
            fn record_str(&mut self, field: &tracing::field::Field, value: &str) {
                self.0.push(format!("{}={value}", field.name()));
            }
        }
        impl tracing::Subscriber for CapturingSubscriber {
            fn enabled(&self, _: &tracing::Metadata<'_>) -> bool {
                true
            }
            fn new_span(&self, _: &tracing::span::Attributes<'_>) -> tracing::span::Id {
                tracing::span::Id::from_u64(1)
            }
            fn record(&self, _: &tracing::span::Id, _: &tracing::span::Record<'_>) {}
            fn record_follows_from(&self, _: &tracing::span::Id, _: &tracing::span::Id) {}
            fn event(&self, event: &tracing::Event<'_>) {
                let mut guard = self.0.lock().unwrap();
                let mut visitor = FieldRecorder(&mut guard);
                event.record(&mut visitor);
            }
            fn enter(&self, _: &tracing::span::Id) {}
            fn exit(&self, _: &tracing::span::Id) {}
        }

        let captured = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let subscriber = CapturingSubscriber(std::sync::Arc::clone(&captured));
        tracing::subscriber::with_default(subscriber, || {
            tracing::info!(secret_disp = %secret, secret_dbg = ?secret, "router auth check");
        });
        let joined = captured.lock().unwrap().join(" ");
        assert!(joined.contains("[REDACTED]"));
        assert!(!joined.contains(raw));
    }

    #[test]
    fn secret_store_crud_and_empty_key_rejected() {
        let store = InMemorySecretStore::new();
        assert!(!store.has_secret("openai_api_key").unwrap());
        assert_eq!(store.get_secret("openai_api_key").unwrap(), None);

        store
            .set_secret("openai_api_key", RedactedSecret::new("sk-test-123"))
            .unwrap();
        assert!(store.has_secret("openai_api_key").unwrap());
        assert_eq!(
            store
                .get_secret("openai_api_key")
                .unwrap()
                .unwrap()
                .expose_secret(),
            "sk-test-123"
        );

        assert!(store.delete_secret("openai_api_key").unwrap());
        assert!(!store.delete_secret("openai_api_key").unwrap());
        assert!(matches!(
            store.get_secret("   "),
            Err(SecretStoreError::InvalidKey(_))
        ));
    }

    #[test]
    fn circuit_breaker_state_machine_and_single_probe() {
        let cb = CircuitBreaker::new(CircuitBreakerConfig {
            failure_threshold: 1,
            cooldown: Duration::from_millis(100),
        });
        let t0 = Instant::now();

        assert_eq!(cb.allow_request("ep1", t0), CircuitDecision::Allow);
        assert!(cb.record_failure("ep1", TripReason::RateLimited429, t0));
        assert_eq!(cb.snapshot("ep1", t0).state, CircuitStateKind::Open);

        // During cooldown -> rejected immediately.
        assert!(matches!(
            cb.allow_request("ep1", t0 + Duration::from_millis(50)),
            CircuitDecision::RejectOpen { .. }
        ));

        // After cooldown -> exactly one half-open probe admitted.
        let t_after = t0 + Duration::from_millis(120);
        assert_eq!(
            cb.allow_request("ep1", t_after),
            CircuitDecision::AllowHalfOpenProbe
        );
        assert!(matches!(
            cb.allow_request("ep1", t_after),
            CircuitDecision::RejectOpen { .. }
        ));

        // Probe fails -> immediately re-opens.
        assert!(cb.record_failure("ep1", TripReason::ServerError5xx(503), t_after));
        assert_eq!(cb.snapshot("ep1", t_after).state, CircuitStateKind::Open);

        // Next cooldown expires -> probe succeeds -> closes cleanly.
        let t_recover = t_after + Duration::from_millis(150);
        assert_eq!(
            cb.allow_request("ep1", t_recover),
            CircuitDecision::AllowHalfOpenProbe
        );
        cb.record_success("ep1");
        assert_eq!(
            cb.snapshot("ep1", t_recover).state,
            CircuitStateKind::Closed
        );
        assert_eq!(cb.allow_request("ep1", t_recover), CircuitDecision::Allow);
    }

    #[test]
    fn zdr_gate_hard_blocks_non_zdr_and_always_allows_ollama() {
        let non_zdr = ModelEndpoint::openrouter_free("model-a:free").with_supports_zdr(false);
        let ollama = ModelEndpoint::new(ProviderKind::Ollama, "llama3.2").with_supports_zdr(false);
        assert!(ollama.effective_supports_zdr());
        assert!(!non_zdr.effective_supports_zdr());

        // Only non-ZDR endpoint -> hard ZdrPolicyViolation (never silent downgrade).
        let err = ZdrGate::filter_endpoints(std::slice::from_ref(&non_zdr), true).unwrap_err();
        assert!(matches!(err, RouterError::ZdrPolicyViolation { .. }));

        // Mixed pool -> only Ollama survives when ZDR is enforced.
        let pool = vec![non_zdr, ollama];
        let allowed = ZdrGate::filter_endpoints(&pool, true).unwrap();
        assert_eq!(allowed.len(), 1);
        assert_eq!(allowed[0].provider, ProviderKind::Ollama);

        // Even if caller sets preferred_model to the non-ZDR endpoint, zdr_only blocks it.
        let secrets = std::sync::Arc::new(InMemorySecretStore::new());
        let router = ModelRouter::new(
            pool,
            secrets,
            RouterConfig {
                zdr_only: true,
                bypass_proxy: true,
                ..RouterConfig::default()
            },
        )
        .unwrap();
        let req = ChatRequest::user_prompt("confidential")
            .with_preferred_model("model-a:free")
            .with_preferred_provider(ProviderKind::OpenRouterFree);
        let (selected, zdr_enforced) = router.select_candidates(&req).unwrap();
        assert!(zdr_enforced);
        assert_eq!(selected.len(), 1);
        assert_eq!(selected[0].provider, ProviderKind::Ollama);
    }

    #[test]
    fn default_free_pool_builder_populates_multiple_free_endpoints() {
        let secrets = std::sync::Arc::new(InMemorySecretStore::new());
        let router =
            ModelRouter::with_default_openrouter_free_pool(secrets, RouterConfig::default())
                .unwrap();
        assert!(router.endpoints().len() >= 3);
        assert!(router
            .endpoints()
            .iter()
            .all(|ep| is_free_pool_provider(ep.provider) && ep.model_id.ends_with(":free")));
    }

    #[test]
    fn provider_adapters_serialize_and_parse_correctly() {
        let req = ChatRequest::new(vec![
            ChatMessage::system("Be concise."),
            ChatMessage::user("Hi"),
        ])
        .with_temperature(0.2)
        .with_max_tokens(256);
        let config = RouterConfig::default();

        // 1. OpenRouter with ZDR enforced injects provider.data_collection = "deny".
        let or_ep = ModelEndpoint::openrouter_free("meta-llama/llama-3.3-70b-instruct:free")
            .with_supports_zdr(true);
        let or_req = ProviderAdapter::build_request(
            &or_ep,
            &req,
            Some(RedactedSecret::new("or-key")),
            true,
            &config,
        );
        assert!(or_req.url.ends_with("/chat/completions"));
        assert_eq!(or_req.body["provider"]["data_collection"], "deny");
        assert_eq!(or_req.body["provider"]["zdr"], true);

        let or_parsed = ProviderAdapter::parse_response(
            ProviderKind::OpenRouterFree,
            &or_ep.model_id,
            br#"{"model":"meta-llama/llama-3.3-70b-instruct:free","choices":[{"message":{"role":"assistant","content":"Hello!"}}],"usage":{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15}}"#,
        )
        .unwrap();
        assert_eq!(or_parsed.content, "Hello!");
        assert_eq!(or_parsed.usage.unwrap().total_tokens, 15);

        // 2. Anthropic Messages API extracts system prompt and uses x-api-key.
        let ant_ep = ModelEndpoint::new(ProviderKind::Anthropic, "claude-3-5-sonnet-latest");
        let ant_req = ProviderAdapter::build_request(
            &ant_ep,
            &req,
            Some(RedactedSecret::new("ant-key")),
            false,
            &config,
        );
        assert!(ant_req.url.ends_with("/messages"));
        assert_eq!(ant_req.body["system"], "Be concise.");
        assert_eq!(ant_req.body["messages"].as_array().unwrap().len(), 1);
        assert_eq!(ant_req.body["max_tokens"], 256);
        assert!(matches!(
            ant_req.auth,
            Some(AuthHeader::Header { ref name, .. }) if name == "x-api-key"
        ));

        let ant_parsed = ProviderAdapter::parse_response(
            ProviderKind::Anthropic,
            &ant_ep.model_id,
            br#"{"model":"claude-3-5-sonnet-latest","content":[{"type":"text","text":"Bonjour"}],"usage":{"input_tokens":12,"output_tokens":3}}"#,
        )
        .unwrap();
        assert_eq!(ant_parsed.content, "Bonjour");
        assert_eq!(ant_parsed.usage.unwrap().total_tokens, 15);

        // 3. Ollama local /api/chat requires no secret.
        let ollama_ep = ModelEndpoint::ollama("qwen2.5:14b");
        assert_eq!(ollama_ep.base_url, DEFAULT_OLLAMA_BASE_URL);
        let ollama_req = ProviderAdapter::build_request(&ollama_ep, &req, None, true, &config);
        assert_eq!(ollama_req.url, "http://localhost:11434/api/chat");
        assert!(ollama_req.auth.is_none());
        assert_eq!(ollama_req.body["stream"], false);
        assert_eq!(ollama_req.body["options"]["num_predict"], 256);

        let ollama_parsed = ProviderAdapter::parse_response(
            ProviderKind::Ollama,
            &ollama_ep.model_id,
            br#"{"model":"qwen2.5:14b","message":{"role":"assistant","content":"Local reply"},"prompt_eval_count":8,"eval_count":4}"#,
        )
        .unwrap();
        assert_eq!(ollama_parsed.content, "Local reply");
        assert_eq!(ollama_parsed.usage.unwrap().total_tokens, 12);
    }

    #[test]
    fn router_config_serde_cannot_enable_test_loopback_escape_hatch() {
        let json = r#"{
            "zdr_only": false,
            "ttft_timeout_ms": 4000,
            "request_timeout_ms": 60000,
            "circuit_cooldown_ms": 30000,
            "circuit_failure_threshold": 1,
            "openrouter_referer": "https://projectprism.app",
            "openrouter_title": "Project Prism",
            "bypass_proxy": true,
            "allow_insecure_local_endpoints_for_test": true
        }"#;
        let parsed: RouterConfig = serde_json::from_str(json).expect("deserialize RouterConfig");
        assert!(
            !parsed.allow_insecure_local_endpoints_for_test,
            "allow_insecure_local_endpoints_for_test must never be deserializable from config"
        );
        assert_eq!(parsed.max_response_bytes, MAX_LLM_RESPONSE_BYTES);
        assert_eq!(
            parsed.effective_max_response_bytes(),
            MAX_LLM_RESPONSE_BYTES
        );

        // External config cannot raise response limit above MAX_LLM_RESPONSE_BYTES or set 0.
        let oversized_cfg: RouterConfig =
            serde_json::from_str(r#"{"zdr_only":false,"ttft_timeout_ms":4000,"request_timeout_ms":60000,"circuit_cooldown_ms":30000,"circuit_failure_threshold":1,"openrouter_referer":"","openrouter_title":"","bypass_proxy":false,"max_response_bytes":536870912}"#)
                .expect("deserialize oversized max_response_bytes");
        assert_eq!(
            oversized_cfg.effective_max_response_bytes(),
            MAX_LLM_RESPONSE_BYTES
        );

        let zero_cfg = RouterConfig::default().with_max_response_bytes(0);
        assert_eq!(
            zero_cfg.effective_max_response_bytes(),
            MAX_LLM_RESPONSE_BYTES
        );
        let custom_cfg = RouterConfig::default().with_max_response_bytes(8192);
        assert_eq!(custom_cfg.effective_max_response_bytes(), 8192);
    }

    #[test]
    fn model_router_default_config_blocks_ssrf_and_plaintext_http() {
        let secrets: std::sync::Arc<dyn SecretStore> =
            std::sync::Arc::new(InMemorySecretStore::new());
        let bad_endpoints = [
            ModelEndpoint::new(ProviderKind::OpenAi, "gpt-4o-mini")
                .with_base_url("http://api.openai.com/v1"),
            ModelEndpoint::new(ProviderKind::Anthropic, "claude-3-5-sonnet-latest")
                .with_base_url("https://169.254.169.254/latest/meta-data"),
            ModelEndpoint::openrouter_free("model:free")
                .with_base_url("https://[::ffff:169.254.169.254]/v1"),
            ModelEndpoint::new(ProviderKind::Ollama, "llama3.2")
                .with_base_url("http://169.254.169.254:11434"),
        ];

        for ep in bad_endpoints {
            let err = ModelRouter::new(
                vec![ep],
                std::sync::Arc::clone(&secrets),
                RouterConfig::default(),
            )
            .expect_err("default ModelRouter must reject unsafe endpoint URL");
            assert!(matches!(err, RouterError::InvalidEndpointUrl { .. }));
        }

        // Valid Ollama loopback + valid HTTPS remote provider succeed under default config.
        let good = vec![
            ModelEndpoint::ollama("llama3.2").with_base_url("http://127.0.0.1:11434"),
            ModelEndpoint::new(ProviderKind::Anthropic, "claude-3-5-sonnet-latest"),
        ];
        assert!(ModelRouter::new(good, secrets, RouterConfig::default()).is_ok());
    }
}
