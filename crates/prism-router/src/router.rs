//! Asynchronous multi-provider model router with sub-100ms circuit-breaker
//! failover, TTFT timeout detection, and Zero Data Retention (ZDR) gating.

use crate::circuit_breaker::{CircuitBreaker, CircuitBreakerConfig, CircuitDecision, TripReason};
use crate::provider::{AuthHeader, PreparedHttpRequest, ProviderAdapter};
use crate::secret::{RedactedSecret, SecretStore};
use crate::types::{
    AttemptFailureKind, ChatRequest, ChatResponse, EndpointAttemptError, ModelEndpoint,
    ProviderKind, RouterConfig, RouterError,
};
use crate::zdr::ZdrGate;
use reqwest::header::{HeaderName, HeaderValue, AUTHORIZATION};
use std::fmt;
use std::sync::Arc;
use std::time::{Duration, Instant};

/// Default curated OpenRouter `:free` fallback model pool.
pub const DEFAULT_OPENROUTER_FREE_MODELS: &[&str] = &[
    "meta-llama/llama-3.3-70b-instruct:free",
    "google/gemma-3-27b-it:free",
    "qwen/qwen-2.5-72b-instruct:free",
];

/// Multi-provider asynchronous LLM router with fast circuit-breaker failover.
pub struct ModelRouter {
    client: reqwest::Client,
    config: RouterConfig,
    endpoints: Vec<ModelEndpoint>,
    secret_store: Arc<dyn SecretStore>,
    circuit_breaker: Arc<CircuitBreaker>,
}

impl fmt::Debug for ModelRouter {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ModelRouter")
            .field("config", &self.config)
            .field("endpoints", &self.endpoints)
            .field("secret_store", &"[REDACTED]")
            .field("circuit_breaker", &self.circuit_breaker)
            .finish()
    }
}

impl ModelRouter {
    /// Creates a new [`ModelRouter`] with the given endpoints, secret store, and configuration.
    pub fn new(
        endpoints: Vec<ModelEndpoint>,
        secret_store: Arc<dyn SecretStore>,
        config: RouterConfig,
    ) -> Result<Self, RouterError> {
        let connect_timeout = Duration::from_millis(config.ttft_timeout_ms.max(100));
        let mut builder = reqwest::Client::builder()
            .pool_idle_timeout(Duration::from_secs(60))
            .connect_timeout(connect_timeout);

        if config.bypass_proxy {
            builder = builder.no_proxy();
        }

        let client = builder
            .build()
            .map_err(|err| RouterError::HttpClientInit(err.to_string()))?;

        let circuit_breaker = Arc::new(CircuitBreaker::new(CircuitBreakerConfig {
            failure_threshold: config.circuit_failure_threshold.max(1),
            cooldown: Duration::from_millis(config.circuit_cooldown_ms),
        }));

        Ok(Self {
            client,
            config,
            endpoints,
            secret_store,
            circuit_breaker,
        })
    }

    /// Creates a router pre-configured with the default OpenRouter `:free` model pool.
    pub fn with_default_openrouter_free_pool(
        secret_store: Arc<dyn SecretStore>,
        config: RouterConfig,
    ) -> Result<Self, RouterError> {
        let endpoints = DEFAULT_OPENROUTER_FREE_MODELS
            .iter()
            .enumerate()
            .map(|(idx, model_id)| {
                ModelEndpoint::openrouter_free(*model_id).with_priority((idx as u32 + 1) * 10)
            })
            .collect();
        Self::new(endpoints, secret_store, config)
    }

    /// Returns the shared circuit breaker for observability and testing.
    pub fn circuit_breaker(&self) -> &Arc<CircuitBreaker> {
        &self.circuit_breaker
    }

    /// Returns the router configuration.
    pub fn config(&self) -> &RouterConfig {
        &self.config
    }

    /// Returns the configured model endpoints.
    pub fn endpoints(&self) -> &[ModelEndpoint] {
        &self.endpoints
    }

    /// Applies the ZDR hard gate and orders candidate endpoints for `request`.
    ///
    /// Returns `(ordered_candidates, zdr_enforced)`.
    pub fn select_candidates<'a>(
        &'a self,
        request: &ChatRequest,
    ) -> Result<(Vec<&'a ModelEndpoint>, bool), RouterError> {
        let zdr_enforced = ZdrGate::is_enforced(&self.config, request);
        let mut candidates = ZdrGate::filter_endpoints(&self.endpoints, zdr_enforced)?;

        candidates.sort_by_key(|ep| {
            let model_mismatch = match request.preferred_model.as_deref() {
                Some(preferred) if ep.model_id == preferred => 0u8,
                Some(_) => 1u8,
                None => 0u8,
            };
            let provider_mismatch = match request.preferred_provider {
                Some(preferred) if ep.provider == preferred => 0u8,
                Some(_) => 1u8,
                None => 0u8,
            };
            (model_mismatch, provider_mismatch, ep.priority)
        });

        Ok((candidates, zdr_enforced))
    }

    /// Routes `request` across healthy, ZDR-compliant candidate endpoints with
    /// sub-100ms circuit-breaker failover on HTTP 429, 5xx, connection errors,
    /// or TTFT timeouts.
    pub async fn chat(&self, request: &ChatRequest) -> Result<ChatResponse, RouterError> {
        if request.messages.is_empty() {
            return Err(RouterError::InvalidRequest(
                "messages must not be empty".to_string(),
            ));
        }

        let overall_start = Instant::now();
        let (candidates, zdr_enforced) = self.select_candidates(request)?;

        let mut failures: Vec<EndpointAttemptError> = Vec::new();
        let mut dispatched_attempts: usize = 0;
        let mut failover_started_at: Option<Instant> = None;

        let ttft_budget = Duration::from_millis(self.config.ttft_timeout_ms.max(1));
        let total_budget = Duration::from_millis(
            self.config
                .request_timeout_ms
                .max(self.config.ttft_timeout_ms.max(1)),
        );

        for endpoint in candidates {
            let now = Instant::now();
            let decision = self.circuit_breaker.allow_request(&endpoint.id, now);
            let is_half_open_probe = match decision {
                CircuitDecision::Allow => false,
                CircuitDecision::AllowHalfOpenProbe => {
                    tracing::debug!(
                        endpoint_id = %endpoint.id,
                        provider = %endpoint.provider,
                        model_id = %endpoint.model_id,
                        "allowing half-open probe for endpoint"
                    );
                    true
                }
                CircuitDecision::RejectOpen { remaining } => {
                    tracing::debug!(
                        endpoint_id = %endpoint.id,
                        remaining_ms = remaining.as_millis() as u64,
                        "skipping endpoint with open circuit"
                    );
                    failover_started_at.get_or_insert_with(Instant::now);
                    failures.push(EndpointAttemptError {
                        endpoint_id: endpoint.id.clone(),
                        provider: endpoint.provider,
                        model_id: endpoint.model_id.clone(),
                        kind: AttemptFailureKind::CircuitOpen {
                            remaining_ms: remaining.as_millis() as u64,
                        },
                        detail: format!(
                            "circuit open ({}ms cooldown remaining)",
                            remaining.as_millis()
                        ),
                    });
                    continue;
                }
            };

            let secret = match self.resolve_secret(endpoint) {
                Ok(secret) => secret,
                Err(missing_key) => {
                    if is_half_open_probe {
                        self.circuit_breaker.release_half_open_probe(&endpoint.id);
                    }
                    failover_started_at.get_or_insert_with(Instant::now);
                    failures.push(EndpointAttemptError {
                        endpoint_id: endpoint.id.clone(),
                        provider: endpoint.provider,
                        model_id: endpoint.model_id.clone(),
                        kind: AttemptFailureKind::MissingSecret {
                            secret_key: missing_key.clone(),
                        },
                        detail: format!("missing required secret for key '{missing_key}'"),
                    });
                    continue;
                }
            };

            let prepared = ProviderAdapter::build_request(
                endpoint,
                request,
                secret,
                zdr_enforced,
                &self.config,
            );
            let req_builder = match self.build_reqwest(&prepared) {
                Ok(builder) => builder,
                Err(detail) => {
                    if is_half_open_probe {
                        self.circuit_breaker.release_half_open_probe(&endpoint.id);
                    }
                    failover_started_at.get_or_insert_with(Instant::now);
                    failures.push(EndpointAttemptError {
                        endpoint_id: endpoint.id.clone(),
                        provider: endpoint.provider,
                        model_id: endpoint.model_id.clone(),
                        kind: AttemptFailureKind::ConnectionError,
                        detail,
                    });
                    continue;
                }
            };

            let failover_switch_duration = failover_started_at.map(|started| started.elapsed());
            dispatched_attempts += 1;

            match self
                .dispatch_single(endpoint, req_builder, ttft_budget, total_budget)
                .await
            {
                Ok(outcome) => {
                    self.circuit_breaker.record_success(&endpoint.id);
                    let failover_elapsed_us = failover_switch_duration
                        .map(|d| d.as_micros() as u64)
                        .unwrap_or(0);
                    let failover_elapsed_ms = failover_switch_duration
                        .map(|d| d.as_millis() as u64)
                        .unwrap_or(0);
                    let total_elapsed_ms = overall_start.elapsed().as_millis() as u64;

                    tracing::debug!(
                        endpoint_id = %endpoint.id,
                        provider = %endpoint.provider,
                        model_id = %outcome.parsed.model_id,
                        ttft_ms = outcome.ttft_ms,
                        failover_elapsed_us,
                        attempts = dispatched_attempts,
                        zdr_enforced,
                        "chat request fulfilled"
                    );

                    return Ok(ChatResponse {
                        content: outcome.parsed.content,
                        provider: endpoint.provider,
                        model_id: outcome.parsed.model_id,
                        endpoint_id: endpoint.id.clone(),
                        usage: outcome.parsed.usage,
                        ttft_ms: outcome.ttft_ms,
                        total_elapsed_ms,
                        failover_elapsed_ms,
                        failover_elapsed_us,
                        attempts: dispatched_attempts,
                        zdr_enforced,
                    });
                }
                Err(attempt_err) => {
                    let failure_time = Instant::now();
                    if let Some(reason) = attempt_err.trip_reason {
                        let tripped =
                            self.circuit_breaker
                                .record_failure(&endpoint.id, reason, failure_time);
                        tracing::warn!(
                            endpoint_id = %endpoint.id,
                            provider = %endpoint.provider,
                            model_id = %endpoint.model_id,
                            circuit_tripped = tripped,
                            detail = %attempt_err.record.detail,
                            "endpoint failed; initiating failover"
                        );
                    } else if is_half_open_probe {
                        self.circuit_breaker.release_half_open_probe(&endpoint.id);
                    }
                    failover_started_at = Some(failure_time);
                    failures.push(attempt_err.record);
                }
            }
        }

        Err(RouterError::AllModelsFailed { attempts: failures })
    }

    fn resolve_secret(&self, endpoint: &ModelEndpoint) -> Result<Option<RedactedSecret>, String> {
        let Some(key_name) = endpoint.secret_key.as_deref() else {
            if endpoint.provider.requires_secret() {
                return Err(endpoint
                    .provider
                    .default_secret_key()
                    .unwrap_or("unspecified_secret_key")
                    .to_string());
            }
            return Ok(None);
        };

        match self.secret_store.get_secret(key_name) {
            Ok(Some(secret)) if !secret.is_empty() => Ok(Some(secret)),
            Ok(_) if !endpoint.provider.requires_secret() => Ok(None),
            Ok(_) => Err(key_name.to_string()),
            Err(_) => Err(key_name.to_string()),
        }
    }

    fn build_reqwest(
        &self,
        prepared: &PreparedHttpRequest,
    ) -> Result<reqwest::RequestBuilder, String> {
        let body_bytes = serde_json::to_vec(&prepared.body)
            .map_err(|err| format!("failed to serialize request body: {err}"))?;

        let mut builder = self.client.post(&prepared.url).body(body_bytes);

        for (name, value) in &prepared.headers {
            let header_name = HeaderName::from_bytes(name.as_bytes())
                .map_err(|_| format!("invalid header name '{name}'"))?;
            let header_val = HeaderValue::from_str(value)
                .map_err(|_| format!("invalid header value for '{name}'"))?;
            builder = builder.header(header_name, header_val);
        }

        if let Some(auth) = &prepared.auth {
            match auth {
                AuthHeader::Bearer(secret) => {
                    let value = format!("Bearer {}", secret.expose_secret());
                    let header_val = HeaderValue::from_str(&value)
                        .map_err(|_| "invalid authorization bearer header value".to_string())?;
                    builder = builder.header(AUTHORIZATION, header_val);
                }
                AuthHeader::Header { name, secret } => {
                    let header_name = HeaderName::from_bytes(name.as_bytes())
                        .map_err(|_| format!("invalid auth header name '{name}'"))?;
                    let header_val = HeaderValue::from_str(secret.expose_secret())
                        .map_err(|_| format!("invalid auth header value for '{name}'"))?;
                    builder = builder.header(header_name, header_val);
                }
            }
        }

        Ok(builder)
    }

    async fn dispatch_single(
        &self,
        endpoint: &ModelEndpoint,
        req_builder: reqwest::RequestBuilder,
        ttft_budget: Duration,
        total_budget: Duration,
    ) -> Result<DispatchSuccess, SingleAttemptFailure> {
        let attempt_start = Instant::now();

        // Phase 1: Wait for HTTP response status + headers within TTFT budget.
        let mut response = match tokio::time::timeout(ttft_budget, req_builder.send()).await {
            Ok(Ok(resp)) => resp,
            Ok(Err(err)) => {
                let detail = sanitize_reqwest_error(&err);
                return Err(SingleAttemptFailure {
                    record: EndpointAttemptError {
                        endpoint_id: endpoint.id.clone(),
                        provider: endpoint.provider,
                        model_id: endpoint.model_id.clone(),
                        kind: AttemptFailureKind::ConnectionError,
                        detail: detail.clone(),
                    },
                    trip_reason: Some(TripReason::ConnectionError(detail)),
                });
            }
            Err(_) => {
                let elapsed_ms = attempt_start.elapsed().as_millis() as u64;
                let timeout_ms = ttft_budget.as_millis() as u64;
                return Err(SingleAttemptFailure {
                    record: EndpointAttemptError {
                        endpoint_id: endpoint.id.clone(),
                        provider: endpoint.provider,
                        model_id: endpoint.model_id.clone(),
                        kind: AttemptFailureKind::TtftTimeout {
                            elapsed_ms,
                            timeout_ms,
                        },
                        detail: format!(
                            "TTFT timeout waiting for response headers ({elapsed_ms}ms > {timeout_ms}ms)"
                        ),
                    },
                    trip_reason: Some(TripReason::TtftTimeout {
                        elapsed_ms,
                        timeout_ms,
                    }),
                });
            }
        };

        let status = response.status();
        let status_code = status.as_u16();
        if status_code == 429 {
            return Err(SingleAttemptFailure {
                record: EndpointAttemptError {
                    endpoint_id: endpoint.id.clone(),
                    provider: endpoint.provider,
                    model_id: endpoint.model_id.clone(),
                    kind: AttemptFailureKind::RateLimited429,
                    detail: "HTTP 429 Too Many Requests".to_string(),
                },
                trip_reason: Some(TripReason::RateLimited429),
            });
        }

        if status.is_server_error() {
            return Err(SingleAttemptFailure {
                record: EndpointAttemptError {
                    endpoint_id: endpoint.id.clone(),
                    provider: endpoint.provider,
                    model_id: endpoint.model_id.clone(),
                    kind: AttemptFailureKind::ServerError5xx {
                        status: status_code,
                    },
                    detail: format!("HTTP {status_code} server error"),
                },
                trip_reason: Some(TripReason::ServerError5xx(status_code)),
            });
        }

        if !status.is_success() {
            return Err(SingleAttemptFailure {
                record: EndpointAttemptError {
                    endpoint_id: endpoint.id.clone(),
                    provider: endpoint.provider,
                    model_id: endpoint.model_id.clone(),
                    kind: AttemptFailureKind::ClientError4xx {
                        status: status_code,
                    },
                    detail: format!("HTTP {status_code} client error"),
                },
                trip_reason: None,
            });
        }

        // Phase 2: Wait for first non-empty response body chunk within remaining TTFT budget.
        let mut body_bytes = Vec::new();
        let first_chunk_received = loop {
            let remaining_ttft = ttft_budget.saturating_sub(attempt_start.elapsed());
            if remaining_ttft.is_zero() {
                let elapsed_ms = attempt_start.elapsed().as_millis() as u64;
                let timeout_ms = ttft_budget.as_millis() as u64;
                return Err(SingleAttemptFailure {
                    record: EndpointAttemptError {
                        endpoint_id: endpoint.id.clone(),
                        provider: endpoint.provider,
                        model_id: endpoint.model_id.clone(),
                        kind: AttemptFailureKind::TtftTimeout {
                            elapsed_ms,
                            timeout_ms,
                        },
                        detail: format!(
                            "TTFT timeout waiting for first body byte ({elapsed_ms}ms > {timeout_ms}ms)"
                        ),
                    },
                    trip_reason: Some(TripReason::TtftTimeout {
                        elapsed_ms,
                        timeout_ms,
                    }),
                });
            }

            match tokio::time::timeout(remaining_ttft, response.chunk()).await {
                Ok(Ok(Some(chunk))) if chunk.is_empty() => continue,
                Ok(Ok(Some(chunk))) => {
                    body_bytes.extend_from_slice(&chunk);
                    break true;
                }
                Ok(Ok(None)) => break false,
                Ok(Err(err)) => {
                    let detail = sanitize_reqwest_error(&err);
                    return Err(SingleAttemptFailure {
                        record: EndpointAttemptError {
                            endpoint_id: endpoint.id.clone(),
                            provider: endpoint.provider,
                            model_id: endpoint.model_id.clone(),
                            kind: AttemptFailureKind::ConnectionError,
                            detail: detail.clone(),
                        },
                        trip_reason: Some(TripReason::ConnectionError(detail)),
                    });
                }
                Err(_) => {
                    let elapsed_ms = attempt_start.elapsed().as_millis() as u64;
                    let timeout_ms = ttft_budget.as_millis() as u64;
                    return Err(SingleAttemptFailure {
                        record: EndpointAttemptError {
                            endpoint_id: endpoint.id.clone(),
                            provider: endpoint.provider,
                            model_id: endpoint.model_id.clone(),
                            kind: AttemptFailureKind::TtftTimeout {
                                elapsed_ms,
                                timeout_ms,
                            },
                            detail: format!(
                                "TTFT timeout waiting for first body byte ({elapsed_ms}ms > {timeout_ms}ms)"
                            ),
                        },
                        trip_reason: Some(TripReason::TtftTimeout {
                            elapsed_ms,
                            timeout_ms,
                        }),
                    });
                }
            }
        };

        let ttft_ms = attempt_start.elapsed().as_millis() as u64;

        // Phase 3: Read any remaining body chunks within total_budget.
        if first_chunk_received {
            loop {
                let remaining_total = total_budget.saturating_sub(attempt_start.elapsed());
                if remaining_total.is_zero() {
                    let timeout_ms = total_budget.as_millis() as u64;
                    return Err(SingleAttemptFailure {
                        record: EndpointAttemptError {
                            endpoint_id: endpoint.id.clone(),
                            provider: endpoint.provider,
                            model_id: endpoint.model_id.clone(),
                            kind: AttemptFailureKind::RequestTimeout { timeout_ms },
                            detail: format!(
                                "request body read exceeded total timeout ({timeout_ms}ms)"
                            ),
                        },
                        trip_reason: Some(TripReason::ConnectionError(
                            "body read timeout".to_string(),
                        )),
                    });
                }

                match tokio::time::timeout(remaining_total, response.chunk()).await {
                    Ok(Ok(Some(chunk))) => body_bytes.extend_from_slice(&chunk),
                    Ok(Ok(None)) => break,
                    Ok(Err(err)) => {
                        let detail = sanitize_reqwest_error(&err);
                        return Err(SingleAttemptFailure {
                            record: EndpointAttemptError {
                                endpoint_id: endpoint.id.clone(),
                                provider: endpoint.provider,
                                model_id: endpoint.model_id.clone(),
                                kind: AttemptFailureKind::ConnectionError,
                                detail: detail.clone(),
                            },
                            trip_reason: Some(TripReason::ConnectionError(detail)),
                        });
                    }
                    Err(_) => {
                        let timeout_ms = total_budget.as_millis() as u64;
                        return Err(SingleAttemptFailure {
                            record: EndpointAttemptError {
                                endpoint_id: endpoint.id.clone(),
                                provider: endpoint.provider,
                                model_id: endpoint.model_id.clone(),
                                kind: AttemptFailureKind::RequestTimeout { timeout_ms },
                                detail: format!(
                                    "request body read exceeded total timeout ({timeout_ms}ms)"
                                ),
                            },
                            trip_reason: Some(TripReason::ConnectionError(
                                "body read timeout".to_string(),
                            )),
                        });
                    }
                }
            }
        }

        let parsed =
            ProviderAdapter::parse_response(endpoint.provider, &endpoint.model_id, &body_bytes)
                .map_err(|parse_err| SingleAttemptFailure {
                    record: EndpointAttemptError {
                        endpoint_id: endpoint.id.clone(),
                        provider: endpoint.provider,
                        model_id: endpoint.model_id.clone(),
                        kind: AttemptFailureKind::InvalidResponse,
                        detail: parse_err,
                    },
                    trip_reason: None,
                })?;

        Ok(DispatchSuccess { parsed, ttft_ms })
    }
}

struct DispatchSuccess {
    parsed: crate::provider::ParsedProviderResponse,
    ttft_ms: u64,
}

struct SingleAttemptFailure {
    record: EndpointAttemptError,
    trip_reason: Option<TripReason>,
}

fn sanitize_reqwest_error(err: &reqwest::Error) -> String {
    if err.is_timeout() {
        "HTTP request timed out".to_string()
    } else if err.is_connect() {
        "HTTP connection failed".to_string()
    } else if err.is_body() {
        "HTTP body read error".to_string()
    } else {
        "HTTP transport error".to_string()
    }
}

/// Returns `true` if `provider` is part of the OpenRouter `:free` pool.
pub const fn is_free_pool_provider(provider: ProviderKind) -> bool {
    matches!(provider, ProviderKind::OpenRouterFree)
}
