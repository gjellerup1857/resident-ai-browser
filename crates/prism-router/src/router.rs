//! Asynchronous multi-provider model router with sub-100ms circuit-breaker
//! failover, TTFT timeout detection, and Zero Data Retention (ZDR) gating.

use crate::circuit_breaker::{CircuitBreaker, CircuitBreakerConfig, CircuitDecision, TripReason};
use crate::provider::{
    is_ip_forbidden_for_remote, is_ip_strict_loopback, validate_endpoint_url, AuthHeader,
    PreparedHttpRequest, ProviderAdapter,
};
use crate::secret::{RedactedSecret, SecretStore, ZeroizingString};
use crate::types::{
    AttemptFailureKind, ChatRequest, ChatResponse, EndpointAttemptError, ModelEndpoint,
    ProviderKind, RouterConfig, RouterError,
};
use crate::zdr::ZdrGate;
use reqwest::dns::{Addrs as DnsAddrs, Name as DnsName, Resolve as DnsResolve, Resolving};
use reqwest::header::{HeaderName, HeaderValue, AUTHORIZATION, CONTENT_LENGTH};
use reqwest::redirect::Policy as RedirectPolicy;
use std::fmt;
use std::io;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::{Duration, Instant};

/// Hard ceiling (16 MiB) on the size of an upstream LLM HTTP response body.
///
/// Both `Content-Length` headers and streamed response chunks are checked
/// against this cap so a misbehaving or malicious upstream cannot cause OOM.
pub const MAX_LLM_RESPONSE_BYTES: usize = 16 * 1024 * 1024;

/// Default curated OpenRouter `:free` fallback model pool.
pub const DEFAULT_OPENROUTER_FREE_MODELS: &[&str] = &[
    "meta-llama/llama-3.3-70b-instruct:free",
    "google/gemma-3-27b-it:free",
    "qwen/qwen-2.5-72b-instruct:free",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum DnsPolicy {
    /// Remote providers: every resolved IP must be a public routable address.
    PublicOnly,
    /// Local Ollama: every resolved IP must be a strict local loopback address.
    LoopbackOnly,
}

#[cfg(test)]
type CustomDnsLookup = Arc<dyn Fn(&str) -> Result<Vec<SocketAddr>, String> + Send + Sync>;

enum DnsLookupBackend {
    System,
    #[cfg(test)]
    Custom(CustomDnsLookup),
}

/// Connection-time anti-SSRF DNS resolver defending against DNS rebinding and
/// wildcard DNS reflectors (e.g. `169.254.169.254.nip.io`) by validating every
/// resolved IP address before reqwest opens a TCP socket.
struct SsrfSafeDnsResolver {
    policy: DnsPolicy,
    backend: DnsLookupBackend,
}

impl SsrfSafeDnsResolver {
    fn public_only() -> Self {
        Self {
            policy: DnsPolicy::PublicOnly,
            backend: DnsLookupBackend::System,
        }
    }

    fn loopback_only() -> Self {
        Self {
            policy: DnsPolicy::LoopbackOnly,
            backend: DnsLookupBackend::System,
        }
    }

    #[cfg(test)]
    fn with_custom_lookup(policy: DnsPolicy, lookup: CustomDnsLookup) -> Self {
        Self {
            policy,
            backend: DnsLookupBackend::Custom(lookup),
        }
    }
}

fn validate_resolved_addrs(
    host: &str,
    addrs: Vec<SocketAddr>,
    policy: DnsPolicy,
) -> Result<Vec<SocketAddr>, io::Error> {
    if addrs.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::AddrNotAvailable,
            format!("DNS resolution for '{host}' returned no addresses"),
        ));
    }

    for addr in &addrs {
        let ip = addr.ip();
        match policy {
            DnsPolicy::PublicOnly => {
                if is_ip_forbidden_for_remote(ip) {
                    return Err(io::Error::new(
                        io::ErrorKind::PermissionDenied,
                        format!(
                            "DNS resolution for '{host}' blocked: resolved to forbidden non-public IP {ip}"
                        ),
                    ));
                }
            }
            DnsPolicy::LoopbackOnly => {
                if !is_ip_strict_loopback(ip) {
                    return Err(io::Error::new(
                        io::ErrorKind::PermissionDenied,
                        format!(
                            "DNS resolution for Ollama host '{host}' blocked: resolved to non-loopback IP {ip}"
                        ),
                    ));
                }
            }
        }
    }

    Ok(addrs)
}

impl DnsResolve for SsrfSafeDnsResolver {
    fn resolve(&self, name: DnsName) -> Resolving {
        let host = name.as_str().to_string();
        let policy = self.policy;
        match &self.backend {
            DnsLookupBackend::System => Box::pin(async move {
                let resolved: Vec<SocketAddr> = tokio::net::lookup_host((host.as_str(), 0))
                    .await
                    .map_err(|err| -> Box<dyn std::error::Error + Send + Sync> { Box::new(err) })?
                    .collect();
                let validated = validate_resolved_addrs(&host, resolved, policy)
                    .map_err(|err| -> Box<dyn std::error::Error + Send + Sync> { Box::new(err) })?;
                let iter: DnsAddrs = Box::new(validated.into_iter());
                Ok(iter)
            }),
            #[cfg(test)]
            DnsLookupBackend::Custom(lookup) => {
                let lookup = Arc::clone(lookup);
                Box::pin(async move {
                    let resolved = lookup(&host).map_err(
                        |msg| -> Box<dyn std::error::Error + Send + Sync> {
                            Box::new(io::Error::other(msg))
                        },
                    )?;
                    let validated = validate_resolved_addrs(&host, resolved, policy).map_err(
                        |err| -> Box<dyn std::error::Error + Send + Sync> { Box::new(err) },
                    )?;
                    let iter: DnsAddrs = Box::new(validated.into_iter());
                    Ok(iter)
                })
            }
        }
    }
}

/// Multi-provider asynchronous LLM router with fast circuit-breaker failover.
pub struct ModelRouter {
    client: reqwest::Client,
    ollama_client: reqwest::Client,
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
    ///
    /// Validates every endpoint's `base_url` against HTTPS and anti-SSRF rules
    /// and disables automatic HTTP redirects so credentials (`Authorization`,
    /// `x-api-key`) can never be leaked to third-party redirect targets.
    pub fn new(
        endpoints: Vec<ModelEndpoint>,
        secret_store: Arc<dyn SecretStore>,
        config: RouterConfig,
    ) -> Result<Self, RouterError> {
        for endpoint in &endpoints {
            validate_endpoint_url(
                endpoint.provider,
                &endpoint.base_url,
                config.allow_insecure_local_endpoints_for_test,
            )
            .map_err(|reason| RouterError::InvalidEndpointUrl {
                endpoint_id: endpoint.id.clone(),
                reason,
            })?;
        }

        let connect_timeout = Duration::from_millis(config.ttft_timeout_ms.max(100));
        let build_client =
            |resolver: Option<Arc<SsrfSafeDnsResolver>>| -> Result<reqwest::Client, RouterError> {
                let mut builder = reqwest::Client::builder()
                    .pool_idle_timeout(Duration::from_secs(60))
                    .connect_timeout(connect_timeout)
                    .redirect(RedirectPolicy::none());

                if config.bypass_proxy {
                    builder = builder.no_proxy();
                }

                if let Some(dns_resolver) = resolver {
                    builder = builder.dns_resolver(dns_resolver);
                }

                builder
                    .build()
                    .map_err(|err| RouterError::HttpClientInit(err.to_string()))
            };

        let remote_resolver = if config.allow_insecure_local_endpoints_for_test {
            None
        } else {
            Some(Arc::new(SsrfSafeDnsResolver::public_only()))
        };
        let client = build_client(remote_resolver)?;
        let ollama_client = build_client(Some(Arc::new(SsrfSafeDnsResolver::loopback_only())))?;

        let circuit_breaker = Arc::new(CircuitBreaker::new(CircuitBreakerConfig {
            failure_threshold: config.circuit_failure_threshold.max(1),
            cooldown: Duration::from_millis(config.circuit_cooldown_ms),
        }));

        Ok(Self {
            client,
            ollama_client,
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
            let req_builder = match self.build_reqwest(endpoint.provider, &prepared) {
                Ok(builder) => {
                    drop(prepared);
                    builder
                }
                Err(detail) => {
                    drop(prepared);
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
        provider: ProviderKind,
        prepared: &PreparedHttpRequest,
    ) -> Result<reqwest::RequestBuilder, String> {
        // Defense-in-depth: re-verify the fully assembled wire URL right before
        // constructing the outbound HTTP request.
        validate_endpoint_url(
            provider,
            &prepared.url,
            self.config.allow_insecure_local_endpoints_for_test,
        )?;

        let body_bytes = serde_json::to_vec(&prepared.body)
            .map_err(|err| format!("failed to serialize request body: {err}"))?;

        let http_client = if matches!(provider, ProviderKind::Ollama) {
            &self.ollama_client
        } else {
            &self.client
        };
        let mut builder = http_client.post(&prepared.url).body(body_bytes);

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
                    // RAII guard ensures the ephemeral `Bearer <secret>` buffer is
                    // wiped via volatile writes on both success and early error return.
                    let bearer_guard = ZeroizingString::with_prefix("Bearer ", secret);
                    let mut header_val = HeaderValue::from_str(bearer_guard.as_str())
                        .map_err(|_| "invalid authorization bearer header value".to_string())?;
                    header_val.set_sensitive(true);
                    drop(bearer_guard);
                    builder = builder.header(AUTHORIZATION, header_val);
                }
                AuthHeader::Header { name, secret } => {
                    let header_name = HeaderName::from_bytes(name.as_bytes())
                        .map_err(|_| format!("invalid auth header name '{name}'"))?;
                    let mut header_val = HeaderValue::from_str(secret.expose_secret())
                        .map_err(|_| format!("invalid auth header value for '{name}'"))?;
                    header_val.set_sensitive(true);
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

        if status.is_redirection() {
            return Err(SingleAttemptFailure {
                record: EndpointAttemptError {
                    endpoint_id: endpoint.id.clone(),
                    provider: endpoint.provider,
                    model_id: endpoint.model_id.clone(),
                    kind: AttemptFailureKind::RedirectBlocked {
                        status: status_code,
                    },
                    detail: format!("HTTP {status_code} redirect blocked (redirects disabled)"),
                },
                trip_reason: None,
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

        // Enforce declared Content-Length ceiling before reading a single byte.
        let max_response_bytes = self.config.effective_max_response_bytes();
        let declared_len = match check_declared_content_length(&response, max_response_bytes) {
            Ok(len_hint) => len_hint,
            Err(observed_bytes) => {
                drop(response);
                return Err(response_too_large_failure(
                    endpoint,
                    max_response_bytes,
                    observed_bytes,
                    "declared Content-Length exceeded limit",
                ));
            }
        };

        // Phase 2: Wait for first non-empty response body chunk within remaining TTFT budget.
        let initial_cap = declared_len.map(|n| n.min(64 * 1024)).unwrap_or(0);
        let mut body_bytes = Vec::with_capacity(initial_cap);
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
                    if let Err(observed_bytes) =
                        append_bounded_chunk(&mut body_bytes, &chunk, max_response_bytes)
                    {
                        drop(body_bytes);
                        drop(response);
                        return Err(response_too_large_failure(
                            endpoint,
                            max_response_bytes,
                            observed_bytes,
                            "streamed response body exceeded limit",
                        ));
                    }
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

        // Phase 3: Read any remaining body chunks within total_budget and max_response_bytes.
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
                    Ok(Ok(Some(chunk))) if chunk.is_empty() => continue,
                    Ok(Ok(Some(chunk))) => {
                        if let Err(observed_bytes) =
                            append_bounded_chunk(&mut body_bytes, &chunk, max_response_bytes)
                        {
                            drop(body_bytes);
                            drop(response);
                            return Err(response_too_large_failure(
                                endpoint,
                                max_response_bytes,
                                observed_bytes,
                                "streamed response body exceeded limit",
                            ));
                        }
                    }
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

fn check_declared_content_length(
    response: &reqwest::Response,
    limit: usize,
) -> Result<Option<usize>, u64> {
    let limit_u64 = limit as u64;
    if let Some(cl) = response.content_length() {
        if cl > limit_u64 {
            return Err(cl);
        }
    }

    let mut header_hint: Option<usize> = None;
    for header_val in response.headers().get_all(CONTENT_LENGTH) {
        if let Ok(raw) = header_val.to_str() {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                continue;
            }
            match trimmed.parse::<u64>() {
                Ok(parsed) if parsed > limit_u64 => return Err(parsed),
                Ok(parsed) => {
                    header_hint = Some(parsed as usize);
                }
                Err(_) if trimmed.bytes().all(|b| b.is_ascii_digit()) => {
                    // Pure numeric value overflowing u64 necessarily exceeds any memory cap.
                    return Err(u64::MAX);
                }
                Err(_) => {}
            }
        }
    }

    Ok(response
        .content_length()
        .map(|n| n as usize)
        .or(header_hint))
}

fn append_bounded_chunk(body_bytes: &mut Vec<u8>, chunk: &[u8], limit: usize) -> Result<(), u64> {
    let observed = (body_bytes.len() as u64).saturating_add(chunk.len() as u64);
    if observed > limit as u64 {
        body_bytes.clear();
        body_bytes.shrink_to_fit();
        return Err(observed);
    }
    body_bytes.extend_from_slice(chunk);
    Ok(())
}

fn response_too_large_failure(
    endpoint: &ModelEndpoint,
    limit_bytes: usize,
    observed_bytes: u64,
    context: &str,
) -> SingleAttemptFailure {
    SingleAttemptFailure {
        record: EndpointAttemptError {
            endpoint_id: endpoint.id.clone(),
            provider: endpoint.provider,
            model_id: endpoint.model_id.clone(),
            kind: AttemptFailureKind::ResponseTooLarge {
                limit_bytes,
                observed_bytes,
            },
            detail: format!("{context} ({observed_bytes} bytes > {limit_bytes} bytes limit)"),
        },
        trip_reason: Some(TripReason::ResponseTooLarge {
            limit_bytes,
            observed_bytes,
        }),
    }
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
    use std::str::FromStr;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::net::TcpListener;

    fn mock_resolver(
        policy: DnsPolicy,
        mapping: impl Fn(&str) -> Result<Vec<IpAddr>, String> + Send + Sync + 'static,
    ) -> SsrfSafeDnsResolver {
        SsrfSafeDnsResolver::with_custom_lookup(
            policy,
            Arc::new(move |host| {
                mapping(host).map(|ips| ips.into_iter().map(|ip| SocketAddr::new(ip, 0)).collect())
            }),
        )
    }

    #[tokio::test]
    async fn dns_resolver_blocks_rebinding_and_nip_io_private_metadata_and_loopback_ips() {
        let resolver = mock_resolver(DnsPolicy::PublicOnly, |host| match host {
            "127.0.0.1.nip.io" => Ok(vec![IpAddr::V4(Ipv4Addr::new(127, 0, 0, 1))]),
            "169.254.169.254.nip.io" => Ok(vec![IpAddr::V4(Ipv4Addr::new(169, 254, 169, 254))]),
            "10.0.0.1.nip.io" => Ok(vec![IpAddr::V4(Ipv4Addr::new(10, 0, 0, 1))]),
            "dual-record.evil.test" => Ok(vec![
                IpAddr::V4(Ipv4Addr::new(1, 1, 1, 1)),
                IpAddr::V4(Ipv4Addr::new(169, 254, 169, 254)),
            ]),
            "mapped-v6.evil.test" => {
                Ok(vec![IpAddr::V6("::ffff:169.254.169.254".parse().unwrap())])
            }
            "nat64-local.evil.test" => Ok(vec![IpAddr::V6("64:ff9b:1::1".parse().unwrap())]),
            "teredo.evil.test" => Ok(vec![IpAddr::V6("2001::1".parse().unwrap())]),
            "bench-v6.evil.test" => Ok(vec![IpAddr::V6("2001:2::1".parse().unwrap())]),
            "empty.evil.test" => Ok(vec![]),
            "api.openai.com" => Ok(vec![
                IpAddr::V4(Ipv4Addr::new(104, 18, 7, 192)),
                IpAddr::V6("2606:4700:4700::1111".parse().unwrap()),
            ]),
            _ => Err(format!("unexpected host {host}")),
        });

        for blocked_host in [
            "127.0.0.1.nip.io",
            "169.254.169.254.nip.io",
            "10.0.0.1.nip.io",
            "dual-record.evil.test",
            "mapped-v6.evil.test",
            "nat64-local.evil.test",
            "teredo.evil.test",
            "bench-v6.evil.test",
            "empty.evil.test",
        ] {
            let name = DnsName::from_str(blocked_host).expect("valid DNS name");
            let err = match resolver.resolve(name).await {
                Ok(_) => panic!("expected DNS resolver to block '{blocked_host}'"),
                Err(err) => err,
            };
            assert!(
                err.to_string().contains("blocked") || err.to_string().contains("no addresses"),
                "unexpected error for {blocked_host}: {err}"
            );
        }

        // Valid public IPv4 + IPv6 host is permitted.
        let allowed_name = DnsName::from_str("api.openai.com").expect("valid DNS name");
        let addrs: Vec<SocketAddr> = resolver
            .resolve(allowed_name)
            .await
            .expect("public IP host must be allowed")
            .collect();
        assert_eq!(addrs.len(), 2);
        assert_eq!(addrs[0].ip(), IpAddr::V4(Ipv4Addr::new(104, 18, 7, 192)));
        assert_eq!(
            addrs[1].ip(),
            IpAddr::V6("2606:4700:4700::1111".parse().unwrap())
        );
    }

    #[tokio::test]
    async fn dns_resolver_loopback_policy_for_ollama_blocks_non_loopback_and_allows_localhost() {
        let resolver = mock_resolver(DnsPolicy::LoopbackOnly, |host| match host {
            "localhost" => Ok(vec![
                IpAddr::V4(Ipv4Addr::LOCALHOST),
                IpAddr::V6(Ipv6Addr::LOCALHOST),
            ]),
            "poisoned-localhost" => Ok(vec![
                IpAddr::V4(Ipv4Addr::LOCALHOST),
                IpAddr::V4(Ipv4Addr::new(169, 254, 169, 254)),
            ]),
            "public.example.com" => Ok(vec![IpAddr::V4(Ipv4Addr::new(1, 1, 1, 1))]),
            "mapped-loopback" => Ok(vec![IpAddr::V6("::ffff:127.0.0.1".parse().unwrap())]),
            _ => Err(format!("unexpected host {host}")),
        });

        let ok_addrs: Vec<SocketAddr> = resolver
            .resolve(DnsName::from_str("localhost").unwrap())
            .await
            .expect("strict loopback localhost must be allowed")
            .collect();
        assert_eq!(ok_addrs.len(), 2);

        for blocked in [
            "poisoned-localhost",
            "public.example.com",
            "mapped-loopback",
        ] {
            assert!(
                resolver
                    .resolve(DnsName::from_str(blocked).unwrap())
                    .await
                    .is_err(),
                "Ollama loopback-only resolver must reject '{blocked}'"
            );
        }
    }

    #[tokio::test]
    async fn system_dns_resolver_blocks_localhost_for_remote_and_allows_for_ollama() {
        let public_resolver = SsrfSafeDnsResolver::public_only();
        assert!(
            public_resolver
                .resolve(DnsName::from_str("localhost").unwrap())
                .await
                .is_err(),
            "public-only system DNS resolver must reject localhost resolving to loopback"
        );

        let ollama_resolver = SsrfSafeDnsResolver::loopback_only();
        let addrs: Vec<SocketAddr> = ollama_resolver
            .resolve(DnsName::from_str("localhost").unwrap())
            .await
            .expect("loopback-only system DNS resolver must allow localhost")
            .collect();
        assert!(!addrs.is_empty());
        assert!(addrs.iter().all(|a| is_ip_strict_loopback(a.ip())));
    }

    #[tokio::test]
    async fn reqwest_client_with_ssrf_dns_resolver_blocks_tcp_connect_before_dial() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let accepted = Arc::new(AtomicUsize::new(0));
        let accepted_bg = Arc::clone(&accepted);
        tokio::spawn(async move {
            while let Ok((_stream, _)) = listener.accept().await {
                accepted_bg.fetch_add(1, Ordering::SeqCst);
            }
        });

        let resolver = Arc::new(mock_resolver(DnsPolicy::PublicOnly, |_| {
            Ok(vec![IpAddr::V4(Ipv4Addr::LOCALHOST)])
        }));
        let client = reqwest::Client::builder()
            .no_proxy()
            .dns_resolver(resolver)
            .build()
            .unwrap();

        let err = client
            .post(format!(
                "http://127.0.0.1.nip.io:{port}/v1/chat/completions"
            ))
            .send()
            .await
            .expect_err("DNS resolver must block connection before TCP dial");
        assert!(err.is_connect(), "expected connect error, got: {err:?}");
        assert_eq!(
            accepted.load(Ordering::SeqCst),
            0,
            "TCP listener must receive 0 connections when DNS resolver blocks rebinding IP"
        );
    }
}
