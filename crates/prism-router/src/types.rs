//! Core domain types, endpoint definitions, configuration, and errors for `prism-router`.

use crate::router::MAX_LLM_RESPONSE_BYTES;
use crate::secret::SecretStoreError;
use serde::{Deserialize, Serialize};
use std::fmt;
use thiserror::Error;

/// Default local Ollama HTTP base URL.
pub const DEFAULT_OLLAMA_BASE_URL: &str = "http://localhost:11434";

/// Default TTFT (Time To First Token / first response byte) timeout in milliseconds.
pub const DEFAULT_TTFT_TIMEOUT_MS: u64 = 4_000;

/// Default total request timeout in milliseconds.
pub const DEFAULT_REQUEST_TIMEOUT_MS: u64 = 60_000;

/// Default circuit-breaker open cooldown in milliseconds.
pub const DEFAULT_CIRCUIT_COOLDOWN_MS: u64 = 30_000;

fn default_max_response_bytes() -> usize {
    MAX_LLM_RESPONSE_BYTES
}

/// Supported LLM providers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProviderKind {
    OpenRouterFree,
    OpenRouterPaid,
    OpenAi,
    Anthropic,
    Gemini,
    DeepSeek,
    Groq,
    Ollama,
}

impl ProviderKind {
    /// Returns the default API base URL for this provider.
    pub const fn default_base_url(self) -> &'static str {
        match self {
            Self::OpenRouterFree | Self::OpenRouterPaid => "https://openrouter.ai/api/v1",
            Self::OpenAi => "https://api.openai.com/v1",
            Self::Anthropic => "https://api.anthropic.com/v1",
            Self::Gemini => "https://generativelanguage.googleapis.com/v1beta/openai",
            Self::DeepSeek => "https://api.deepseek.com/v1",
            Self::Groq => "https://api.groq.com/openai/v1",
            Self::Ollama => DEFAULT_OLLAMA_BASE_URL,
        }
    }

    /// Returns the default logical key name in [`crate::SecretStore`].
    pub const fn default_secret_key(self) -> Option<&'static str> {
        match self {
            Self::OpenRouterFree | Self::OpenRouterPaid => Some("openrouter_api_key"),
            Self::OpenAi => Some("openai_api_key"),
            Self::Anthropic => Some("anthropic_api_key"),
            Self::Gemini => Some("gemini_api_key"),
            Self::DeepSeek => Some("deepseek_api_key"),
            Self::Groq => Some("groq_api_key"),
            Self::Ollama => None,
        }
    }

    /// Returns `true` if this provider requires an API key or OAuth token.
    pub const fn requires_secret(self) -> bool {
        !matches!(self, Self::Ollama)
    }

    /// Returns `true` if this provider runs locally with zero cloud retention by construction.
    pub const fn is_local_zdr(self) -> bool {
        matches!(self, Self::Ollama)
    }

    /// Returns `true` if this provider routes through OpenRouter.
    pub const fn is_openrouter(self) -> bool {
        matches!(self, Self::OpenRouterFree | Self::OpenRouterPaid)
    }
}

impl fmt::Display for ProviderKind {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let name = match self {
            Self::OpenRouterFree => "openrouter_free",
            Self::OpenRouterPaid => "openrouter_paid",
            Self::OpenAi => "openai",
            Self::Anthropic => "anthropic",
            Self::Gemini => "gemini",
            Self::DeepSeek => "deepseek",
            Self::Groq => "groq",
            Self::Ollama => "ollama",
        };
        f.write_str(name)
    }
}

/// Configuration for a single routable model endpoint.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelEndpoint {
    /// Unique identifier for circuit-breaker tracking and telemetry.
    pub id: String,
    /// Upstream provider type.
    pub provider: ProviderKind,
    /// Provider-specific model identifier (e.g. `meta-llama/llama-3.3-70b-instruct:free`).
    pub model_id: String,
    /// Base URL (e.g. `https://openrouter.ai/api/v1` or `http://localhost:11434`).
    pub base_url: String,
    /// Whether this endpoint enforces Zero Data Retention (ZDR).
    ///
    /// Local [`ProviderKind::Ollama`] endpoints are always treated as ZDR-compliant
    /// regardless of this flag via [`Self::effective_supports_zdr`].
    pub supports_zdr: bool,
    /// Logical key in [`crate::SecretStore`] used to retrieve the API key/token.
    pub secret_key: Option<String>,
    /// Lower values are tried first.
    pub priority: u32,
    /// Optional non-secret HTTP headers to include with outbound requests.
    pub extra_headers: Vec<(String, String)>,
}

impl ModelEndpoint {
    /// Creates a new endpoint with provider defaults.
    pub fn new(provider: ProviderKind, model_id: impl Into<String>) -> Self {
        let model_id = model_id.into();
        let id = format!("{provider}:{model_id}");
        Self {
            id,
            provider,
            model_id,
            base_url: provider.default_base_url().to_string(),
            supports_zdr: provider.is_local_zdr(),
            secret_key: provider.default_secret_key().map(ToString::to_string),
            priority: 100,
            extra_headers: Vec::new(),
        }
    }

    /// Convenience builder for an OpenRouter `:free` pool endpoint.
    pub fn openrouter_free(model_id: impl Into<String>) -> Self {
        Self::new(ProviderKind::OpenRouterFree, model_id)
    }

    /// Convenience builder for a local Ollama endpoint (`http://localhost:11434`, ZDR = true).
    pub fn ollama(model_id: impl Into<String>) -> Self {
        Self::new(ProviderKind::Ollama, model_id).with_supports_zdr(true)
    }

    /// Sets a custom endpoint identifier.
    pub fn with_id(mut self, id: impl Into<String>) -> Self {
        self.id = id.into();
        self
    }

    /// Overrides the base URL (useful for local proxies, custom Ollama ports, or mock servers).
    pub fn with_base_url(mut self, base_url: impl Into<String>) -> Self {
        self.base_url = base_url.into();
        self
    }

    /// Sets whether the endpoint supports Zero Data Retention.
    ///
    /// Local Ollama endpoints always remain ZDR-compliant via [`Self::effective_supports_zdr`].
    pub fn with_supports_zdr(mut self, supports_zdr: bool) -> Self {
        self.supports_zdr = self.provider.is_local_zdr() || supports_zdr;
        self
    }

    /// Overrides the [`crate::SecretStore`] key name used to fetch credentials.
    pub fn with_secret_key(mut self, secret_key: Option<impl Into<String>>) -> Self {
        self.secret_key = secret_key.map(Into::into);
        self
    }

    /// Sets endpoint routing priority (smaller number = higher priority).
    pub fn with_priority(mut self, priority: u32) -> Self {
        self.priority = priority;
        self
    }

    /// Adds a non-secret custom header to outbound requests for this endpoint.
    pub fn with_extra_header(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.extra_headers.push((name.into(), value.into()));
        self
    }

    /// Returns whether this endpoint effectively guarantees Zero Data Retention.
    ///
    /// Local [`ProviderKind::Ollama`] always returns `true`.
    pub const fn effective_supports_zdr(&self) -> bool {
        self.provider.is_local_zdr() || self.supports_zdr
    }
}

/// Role of a chat message in the unified prompt schema.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ChatRole {
    System,
    User,
    Assistant,
}

impl ChatRole {
    /// Returns the wire-level role string (`system`, `user`, `assistant`).
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::System => "system",
            Self::User => "user",
            Self::Assistant => "assistant",
        }
    }
}

/// A single message in a chat conversation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChatMessage {
    pub role: ChatRole,
    pub content: String,
}

impl ChatMessage {
    /// Creates a new chat message.
    pub fn new(role: ChatRole, content: impl Into<String>) -> Self {
        Self {
            role,
            content: content.into(),
        }
    }

    /// Creates a `system` message.
    pub fn system(content: impl Into<String>) -> Self {
        Self::new(ChatRole::System, content)
    }

    /// Creates a `user` message.
    pub fn user(content: impl Into<String>) -> Self {
        Self::new(ChatRole::User, content)
    }

    /// Creates an `assistant` message.
    pub fn assistant(content: impl Into<String>) -> Self {
        Self::new(ChatRole::Assistant, content)
    }
}

/// Unified chat completion request across all supported providers.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ChatRequest {
    pub messages: Vec<ChatMessage>,
    pub temperature: Option<f32>,
    pub max_tokens: Option<u32>,
    /// Optional preferred provider (matching endpoints are prioritized first).
    pub preferred_provider: Option<ProviderKind>,
    /// Optional preferred model ID (matching endpoints are prioritized first).
    pub preferred_model: Option<String>,
    /// Optional per-request ZDR override. Cannot relax `RouterConfig.zdr_only = true`.
    pub require_zdr: bool,
}

impl ChatRequest {
    /// Creates a new chat request with the given messages.
    pub fn new(messages: Vec<ChatMessage>) -> Self {
        Self {
            messages,
            temperature: None,
            max_tokens: None,
            preferred_provider: None,
            preferred_model: None,
            require_zdr: false,
        }
    }

    /// Convenience constructor for a single user prompt.
    pub fn user_prompt(prompt: impl Into<String>) -> Self {
        Self::new(vec![ChatMessage::user(prompt)])
    }

    pub fn with_temperature(mut self, temperature: f32) -> Self {
        self.temperature = Some(temperature);
        self
    }

    pub fn with_max_tokens(mut self, max_tokens: u32) -> Self {
        self.max_tokens = Some(max_tokens);
        self
    }

    pub fn with_preferred_provider(mut self, provider: ProviderKind) -> Self {
        self.preferred_provider = Some(provider);
        self
    }

    pub fn with_preferred_model(mut self, model_id: impl Into<String>) -> Self {
        self.preferred_model = Some(model_id.into());
        self
    }

    pub fn with_require_zdr(mut self, require_zdr: bool) -> Self {
        self.require_zdr = require_zdr;
        self
    }
}

/// Token usage statistics returned by an upstream provider.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct TokenUsage {
    pub prompt_tokens: u32,
    pub completion_tokens: u32,
    pub total_tokens: u32,
}

/// Unified chat completion response with routing and failover telemetry.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChatResponse {
    /// Assistant response text.
    pub content: String,
    /// Provider that fulfilled the request.
    pub provider: ProviderKind,
    /// Actual model ID used to fulfill the request.
    pub model_id: String,
    /// Endpoint ID that fulfilled the request.
    pub endpoint_id: String,
    /// Optional token usage metadata.
    pub usage: Option<TokenUsage>,
    /// Observed Time To First Token (first response header + first body chunk) in milliseconds.
    pub ttft_ms: u64,
    /// End-to-end routing + HTTP execution latency in milliseconds.
    pub total_elapsed_ms: u64,
    /// Failover switching overhead in milliseconds (`0` when the first candidate succeeded).
    pub failover_elapsed_ms: u64,
    /// Failover switching overhead in microseconds (`0` when the first candidate succeeded).
    pub failover_elapsed_us: u64,
    /// Number of endpoints dispatched before receiving a successful response.
    pub attempts: usize,
    /// Whether Zero Data Retention was enforced for this request.
    pub zdr_enforced: bool,
}

/// Global router configuration.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RouterConfig {
    /// When `true`, hard-reject all endpoints where `effective_supports_zdr() == false`.
    pub zdr_only: bool,
    /// Time To First Token timeout before tripping the circuit breaker and failing over.
    pub ttft_timeout_ms: u64,
    /// Total per-attempt request timeout in milliseconds.
    pub request_timeout_ms: u64,
    /// Cooldown duration before an open circuit transitions to half-open probe.
    pub circuit_cooldown_ms: u64,
    /// Consecutive failures needed to open a circuit (default `1` for instant `:free` failover).
    pub circuit_failure_threshold: u32,
    /// OpenRouter `HTTP-Referer` identification header.
    pub openrouter_referer: String,
    /// OpenRouter `X-Title` identification header.
    pub openrouter_title: String,
    /// Bypass system/env HTTP proxies (useful for loopback-only tests or direct connections).
    pub bypass_proxy: bool,
    /// Maximum HTTP response body size (in bytes) accepted from an upstream LLM endpoint
    /// before aborting the stream and failing over (default & hard ceiling: [`MAX_LLM_RESPONSE_BYTES`]).
    #[serde(default = "default_max_response_bytes")]
    pub max_response_bytes: usize,
    /// Test-only escape hatch permitting plain HTTP loopback (`127.0.0.1`,
    /// `localhost`, `[::1]`) base URLs for remote providers when exercising
    /// local mock servers.
    ///
    /// Always defaults to `false` and is excluded from serde deserialization
    /// so external configuration cannot weaken HTTPS / anti-SSRF enforcement.
    #[serde(skip)]
    pub allow_insecure_local_endpoints_for_test: bool,
}

impl Default for RouterConfig {
    fn default() -> Self {
        Self {
            zdr_only: false,
            ttft_timeout_ms: DEFAULT_TTFT_TIMEOUT_MS,
            request_timeout_ms: DEFAULT_REQUEST_TIMEOUT_MS,
            circuit_cooldown_ms: DEFAULT_CIRCUIT_COOLDOWN_MS,
            circuit_failure_threshold: 1,
            openrouter_referer: "https://projectprism.app".to_string(),
            openrouter_title: "Project Prism".to_string(),
            bypass_proxy: false,
            max_response_bytes: MAX_LLM_RESPONSE_BYTES,
            allow_insecure_local_endpoints_for_test: false,
        }
    }
}

impl RouterConfig {
    /// Explicitly toggles the test-only loopback HTTP exception for remote
    /// providers. Production callers MUST leave this `false` (the default).
    pub fn with_allow_insecure_local_endpoints_for_test(mut self, allow: bool) -> Self {
        self.allow_insecure_local_endpoints_for_test = allow;
        self
    }

    /// Overrides the maximum response body size in bytes (clamped to `1..=MAX_LLM_RESPONSE_BYTES`
    /// at runtime; `0` falls back to [`MAX_LLM_RESPONSE_BYTES`]).
    pub fn with_max_response_bytes(mut self, max_response_bytes: usize) -> Self {
        self.max_response_bytes = max_response_bytes;
        self
    }

    /// Returns the effective response size limit enforced during HTTP streaming,
    /// guaranteed never to be `0` and never to exceed [`MAX_LLM_RESPONSE_BYTES`].
    pub const fn effective_max_response_bytes(&self) -> usize {
        if self.max_response_bytes == 0 || self.max_response_bytes > MAX_LLM_RESPONSE_BYTES {
            MAX_LLM_RESPONSE_BYTES
        } else {
            self.max_response_bytes
        }
    }
}

/// Categorized reason why a single candidate endpoint failed or was skipped.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum AttemptFailureKind {
    CircuitOpen {
        remaining_ms: u64,
    },
    RateLimited429,
    ServerError5xx {
        status: u16,
    },
    ClientError4xx {
        status: u16,
    },
    RedirectBlocked {
        status: u16,
    },
    TtftTimeout {
        elapsed_ms: u64,
        timeout_ms: u64,
    },
    RequestTimeout {
        timeout_ms: u64,
    },
    ResponseTooLarge {
        limit_bytes: usize,
        observed_bytes: u64,
    },
    ConnectionError,
    MissingSecret {
        secret_key: String,
    },
    InvalidResponse,
}

/// Sanitized per-endpoint failure record (never contains secret values).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EndpointAttemptError {
    pub endpoint_id: String,
    pub provider: ProviderKind,
    pub model_id: String,
    pub kind: AttemptFailureKind,
    pub detail: String,
}

/// Top-level errors returned by [`crate::ModelRouter`].
#[derive(Debug, Error)]
pub enum RouterError {
    #[error("invalid chat request: {0}")]
    InvalidRequest(String),

    #[error("no model endpoints configured")]
    NoEndpointsConfigured,

    #[error("ZDR policy violation: {reason}")]
    ZdrPolicyViolation { reason: String },

    #[error("all candidate models failed ({} attempt(s))", attempts.len())]
    AllModelsFailed { attempts: Vec<EndpointAttemptError> },

    #[error("secret store error: {0}")]
    SecretStore(#[from] SecretStoreError),

    #[error("invalid endpoint URL for '{endpoint_id}': {reason}")]
    InvalidEndpointUrl { endpoint_id: String, reason: String },

    #[error("failed to initialize HTTP client: {0}")]
    HttpClientInit(String),
}
