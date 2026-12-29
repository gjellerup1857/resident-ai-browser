//! Opt-in OAuth 2.1 + PKCE (`S256`) + RFC 7591 Dynamic Client Registration gateway for
//! `prism-mcp` Remote Mode (`--remote-mode --allowed-public-host <fqdn>`).
//!
//! # Security Invariants
//! - Disabled by default (`HttpServerConfig::remote_oauth == None`).
//! - Never relaxes `127.0.0.1` TCP binding; intended strictly behind an authenticated HTTPS tunnel
//!   such as `cloudflared`.
//! - Enforces exact FQDN allowlist for `Host` validation (rejects wildcards `*`, IP literals, ports,
//!   or foreign hosts).
//! - Mandatory PKCE `S256` verification on every authorization code exchange.
//! - Scoped least-privilege access (`prism:read`, `prism:act`, `prism:debug`), sliding-window rate
//!   limiting, rotating refresh tokens, and immediate `revoke_all()` Kill Switch.

use std::collections::{HashMap, HashSet, VecDeque};
use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::RwLock;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use rand::RngCore;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use url::Url;

use crate::token::constant_time_eq;

/// Default OAuth access token TTL (1 hour).
pub const DEFAULT_ACCESS_TOKEN_TTL_SECS: u64 = 3600;
/// Default refresh token TTL (30 days, single-use rotating so persistent fixed-domain clients
/// never require manual re-authorization across Prism restarts).
pub const DEFAULT_REFRESH_TOKEN_TTL_SECS: u64 = 30 * 86_400;
/// Authorization code TTL (60 seconds, single-use).
pub const AUTH_CODE_TTL_SECS: u64 = 60;
/// Default remote tool-call rate limit per 60-second sliding window.
pub const DEFAULT_REMOTE_RATE_LIMIT_PER_MINUTE: usize = 60;

const HTTPS_SCHEME: &str = "https";
const MAX_OAUTH_STATE_FILE_BYTES: u64 = 256 * 1024;
const OAUTH_STATE_SCHEMA_VERSION: u32 = 1;

/// Least-privilege scopes granted to remote MCP OAuth clients.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum OAuthScope {
    #[serde(rename = "prism:read")]
    PrismRead,
    #[serde(rename = "prism:act")]
    PrismAct,
    #[serde(rename = "prism:debug")]
    PrismDebug,
}

impl OAuthScope {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::PrismRead => "prism:read",
            Self::PrismAct => "prism:act",
            Self::PrismDebug => "prism:debug",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "prism:read" => Some(Self::PrismRead),
            "prism:act" => Some(Self::PrismAct),
            "prism:debug" => Some(Self::PrismDebug),
            _ => None,
        }
    }

    pub fn parse_space_separated(raw: &str) -> Vec<Self> {
        let mut out = Vec::new();
        let mut seen = HashSet::new();
        for token in raw.split_whitespace() {
            if let Some(scope) = Self::parse(token) {
                if seen.insert(scope) {
                    out.push(scope);
                }
            }
        }
        out
    }

    /// Maps an MCP tool name to the minimum required OAuth scope.
    pub fn required_for_tool(tool_name: &str) -> Self {
        match tool_name {
            "prism_list_targets" | "prism_read_page" | "prism_wait_for" => Self::PrismRead,
            "prism_debug_console"
            | "prism_debug_network"
            | "prism_capture_screenshot"
            | "prism_subscribe_dom"
            | "prism_unsubscribe_dom"
            | "prism_read_console_and_errors"
            | "prism_screenshot_viewport" => Self::PrismDebug,
            _ => Self::PrismAct,
        }
    }
}

/// Configuration for opt-in Remote MCP OAuth 2.1 mode.
#[derive(Debug, Clone)]
pub struct RemoteMcpOAuthConfig {
    /// Exact public tunnel hostname (no scheme, no port, no wildcard).
    pub allowed_public_host: String,
    /// Optional path prefix for multi-tenant relays (e.g. `"/d/d_0123456789abcdef"`).
    /// Empty string for root-hosted tunnels.
    pub public_base_path: String,
    pub access_token_ttl: Duration,
    pub refresh_token_ttl: Duration,
    pub rate_limit_per_minute: usize,
    /// Optional `0o600` JSON file path persisting registered OAuth clients and active refresh/access
    /// tokens across app restarts when bound to a fixed public domain. Removed on Kill Switch.
    pub state_file_path: Option<PathBuf>,
}

impl RemoteMcpOAuthConfig {
    pub fn new(allowed_public_host: impl Into<String>) -> Result<Self, &'static str> {
        let host = allowed_public_host.into().trim().to_ascii_lowercase();
        if !validate_public_hostname(&host) {
            return Err("invalid allowed_public_host (must be an exact FQDN without wildcard, scheme, port, or IP)");
        }
        Ok(Self {
            allowed_public_host: host,
            public_base_path: String::new(),
            access_token_ttl: Duration::from_secs(DEFAULT_ACCESS_TOKEN_TTL_SECS),
            refresh_token_ttl: Duration::from_secs(DEFAULT_REFRESH_TOKEN_TTL_SECS),
            rate_limit_per_minute: DEFAULT_REMOTE_RATE_LIMIT_PER_MINUTE,
            state_file_path: None,
        })
    }

    pub fn with_public_base_path(
        mut self,
        raw_path: impl AsRef<str>,
    ) -> Result<Self, &'static str> {
        let normalized = normalize_public_base_path(raw_path.as_ref())?;
        self.public_base_path = normalized;
        Ok(self)
    }

    pub fn with_state_file_path(mut self, path: impl Into<PathBuf>) -> Self {
        self.state_file_path = Some(path.into());
        self
    }

    /// Canonical HTTPS origin without path prefix.
    pub fn origin(&self) -> String {
        let sep = "://";
        format!("{HTTPS_SCHEME}{sep}{}", self.allowed_public_host)
    }

    /// Canonical HTTPS issuer string (including optional `public_base_path`).
    pub fn issuer(&self) -> String {
        format!("{}{}", self.origin(), self.public_base_path)
    }

    /// RFC 9728 path-inserted Protected Resource Metadata URL for `WWW-Authenticate`.
    pub fn protected_resource_metadata_url(&self) -> String {
        format!(
            "{}/.well-known/oauth-protected-resource{}/mcp",
            self.origin(),
            self.public_base_path
        )
    }

    /// Form POST path for browser OAuth consent submission.
    pub fn authorize_decision_path(&self) -> String {
        format!("{}/oauth/authorize/decision", self.public_base_path)
    }
}

/// Validates and normalizes an optional public base path (empty or `/segment[/segment]`).
pub fn normalize_public_base_path(raw: &str) -> Result<String, &'static str> {
    let trimmed = raw.trim().trim_end_matches('/');
    if trimmed.is_empty() {
        return Ok(String::new());
    }
    if !trimmed.starts_with('/') || trimmed.len() > 128 {
        return Err("public_base_path must start with '/' and be <= 128 characters");
    }
    if trimmed.contains("..")
        || trimmed.contains("//")
        || trimmed.contains('?')
        || trimmed.contains('#')
        || trimmed
            .bytes()
            .any(|b| b.is_ascii_whitespace() || b.is_ascii_control())
    {
        return Err("public_base_path contains forbidden characters");
    }
    for segment in trimmed.split('/').skip(1) {
        if segment.is_empty()
            || !segment
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        {
            return Err("public_base_path segments may contain only [A-Za-z0-9_-]");
        }
    }
    Ok(trimmed.to_owned())
}

/// Validates that `host` is a strict, exact public FQDN (no `*`, no port, no IP literal, no path).
pub fn validate_public_hostname(host: &str) -> bool {
    let trimmed = host.trim();
    if trimmed.is_empty() || trimmed.len() > 253 {
        return false;
    }
    if trimmed.contains('*')
        || trimmed.contains(':')
        || trimmed.contains('/')
        || trimmed.contains('@')
        || trimmed.bytes().any(|b| b.is_ascii_whitespace())
    {
        return false;
    }
    if trimmed.parse::<std::net::IpAddr>().is_ok() || !trimmed.contains('.') {
        return false;
    }
    trimmed.split('.').all(|label| {
        !label.is_empty()
            && label.len() <= 63
            && !label.starts_with('-')
            && !label.ends_with('-')
            && label
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-')
    })
}

/// Validates `Host` header when Remote Mode is enabled (loopback OR exact `allowed_public_host`).
pub fn validate_host_header_with_remote(
    hosts: &[String],
    bound_port: u16,
    allowed_public_host: Option<&str>,
) -> bool {
    if crate::http::validate_host_header(hosts, bound_port) {
        return true;
    }
    let Some(public_host) = allowed_public_host else {
        return false;
    };
    if hosts.len() != 1 {
        return false;
    }
    let candidate = hosts[0].trim().to_ascii_lowercase();
    let expected = public_host.trim().to_ascii_lowercase();
    candidate == expected || candidate == format!("{expected}:443")
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RegisteredOAuthClient {
    pub client_id: String,
    pub client_name: String,
    pub redirect_uris: Vec<String>,
}

#[derive(Debug, Clone)]
pub struct PendingAuthorization {
    pub request_id: String,
    pub client_id: String,
    pub client_name: String,
    pub redirect_uri: String,
    pub requested_scopes: Vec<OAuthScope>,
    pub code_challenge: String,
    pub state: Option<String>,
    pub created_at: Instant,
}

#[derive(Debug, Clone)]
struct IssuedAuthCode {
    client_id: String,
    redirect_uri: String,
    scopes: Vec<OAuthScope>,
    code_challenge: String,
    expires_at: Instant,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct IssuedTokenRecord {
    access_token: String,
    refresh_token: String,
    client_id: String,
    scopes: Vec<OAuthScope>,
    access_expires_at_epoch_secs: u64,
    refresh_expires_at_epoch_secs: u64,
}

#[derive(Debug, Serialize, Deserialize)]
struct PersistedOAuthState {
    version: u32,
    allowed_public_host: String,
    #[serde(default)]
    public_base_path: String,
    clients: Vec<RegisteredOAuthClient>,
    tokens: Vec<IssuedTokenRecord>,
}

fn current_epoch_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or(Duration::ZERO)
        .as_secs()
}

/// Verified remote OAuth session attached to an authenticated request.
#[derive(Debug, Clone)]
pub struct VerifiedRemoteSession {
    pub client_id: String,
    pub scopes: Vec<OAuthScope>,
}

impl VerifiedRemoteSession {
    pub fn allows_tool(&self, tool_name: &str) -> bool {
        let required = OAuthScope::required_for_tool(tool_name);
        self.scopes.contains(&required)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OAuthTokenResponse {
    pub access_token: String,
    pub token_type: String,
    pub expires_in: u64,
    pub refresh_token: String,
    pub scope: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OAuthError {
    InvalidRequest(&'static str),
    InvalidClient(&'static str),
    InvalidGrant(&'static str),
    AccessDenied,
    RateLimited,
}

#[derive(Default)]
struct OAuthState {
    clients: HashMap<String, RegisteredOAuthClient>,
    pending_auths: HashMap<String, PendingAuthorization>,
    auth_codes: HashMap<String, IssuedAuthCode>,
    tokens: Vec<IssuedTokenRecord>,
    rate_window: VecDeque<Instant>,
}

/// Thread-safe OAuth 2.1 + PKCE manager for `prism-mcp` Remote Mode with optional `0o600` persistence.
pub struct RemoteOAuthManager {
    config: RemoteMcpOAuthConfig,
    state: RwLock<OAuthState>,
}

impl RemoteOAuthManager {
    pub fn new(config: RemoteMcpOAuthConfig) -> Self {
        let mut initial = OAuthState::default();
        if let Some(ref path) = config.state_file_path {
            if let Some(persisted) = load_persisted_oauth_state(
                path,
                &config.allowed_public_host,
                &config.public_base_path,
            ) {
                let now_epoch = current_epoch_secs();
                for client in persisted.clients {
                    initial.clients.insert(client.client_id.clone(), client);
                }
                for token in persisted.tokens {
                    if token.refresh_expires_at_epoch_secs > now_epoch
                        && initial.clients.contains_key(&token.client_id)
                    {
                        initial.tokens.push(token);
                    }
                }
            }
        }
        Self {
            config,
            state: RwLock::new(initial),
        }
    }

    fn persist_state_locked(&self, guard: &OAuthState) {
        let Some(ref path) = self.config.state_file_path else {
            return;
        };
        let now_epoch = current_epoch_secs();
        let persisted = PersistedOAuthState {
            version: OAUTH_STATE_SCHEMA_VERSION,
            allowed_public_host: self.config.allowed_public_host.clone(),
            public_base_path: self.config.public_base_path.clone(),
            clients: guard.clients.values().cloned().collect(),
            tokens: guard
                .tokens
                .iter()
                .filter(|t| t.refresh_expires_at_epoch_secs > now_epoch)
                .cloned()
                .collect(),
        };
        let _ = write_persisted_oauth_state(path, &persisted);
    }

    pub fn config(&self) -> &RemoteMcpOAuthConfig {
        &self.config
    }

    /// `GET /.well-known/oauth-protected-resource`
    pub fn protected_resource_metadata(&self) -> Value {
        let issuer = self.config.issuer();
        json!({
            "resource": format!("{issuer}/mcp"),
            "authorization_servers": [issuer],
            "bearer_methods_supported": ["header"],
            "scopes_supported": ["prism:read", "prism:act", "prism:debug"]
        })
    }

    /// `GET /.well-known/oauth-authorization-server`
    pub fn authorization_server_metadata(&self) -> Value {
        let issuer = self.config.issuer();
        json!({
            "issuer": issuer,
            "authorization_endpoint": format!("{issuer}/oauth/authorize"),
            "token_endpoint": format!("{issuer}/oauth/token"),
            "registration_endpoint": format!("{issuer}/oauth/register"),
            "revocation_endpoint": format!("{issuer}/oauth/revoke"),
            "response_types_supported": ["code"],
            "grant_types_supported": ["authorization_code", "refresh_token"],
            "token_endpoint_auth_methods_supported": ["none"],
            "code_challenge_methods_supported": ["S256"],
            "authorization_response_iss_parameter_supported": true,
            "scopes_supported": ["prism:read", "prism:act", "prism:debug"]
        })
    }

    /// RFC 7591 Dynamic Client Registration (`POST /oauth/register`).
    pub fn register_client(
        &self,
        client_name: &str,
        redirect_uris: Vec<String>,
    ) -> Result<RegisteredOAuthClient, OAuthError> {
        if redirect_uris.is_empty() || redirect_uris.len() > 8 {
            return Err(OAuthError::InvalidRequest(
                "redirect_uris must contain 1..=8 valid URIs",
            ));
        }
        for uri in &redirect_uris {
            if !is_safe_redirect_uri(uri) {
                return Err(OAuthError::InvalidRequest(
                    "redirect_uri must be HTTPS or loopback 127.0.0.1",
                ));
            }
        }
        let clean_name = client_name.trim();
        let display_name = if clean_name.is_empty() {
            "Remote MCP Client".to_owned()
        } else {
            clean_name.chars().take(80).collect()
        };

        let client = RegisteredOAuthClient {
            client_id: format!("prism_cli_{}", generate_random_hex(16)),
            client_name: display_name,
            redirect_uris,
        };
        let mut guard = self.state.write().unwrap_or_else(|e| e.into_inner());
        guard
            .clients
            .insert(client.client_id.clone(), client.clone());
        self.persist_state_locked(&guard);
        Ok(client)
    }

    /// Creates a pending authorization request awaiting native macOS `NSPanel` user consent.
    pub fn create_pending_authorization(
        &self,
        client_id: &str,
        redirect_uri: &str,
        requested_scope_str: &str,
        code_challenge: &str,
        code_challenge_method: &str,
        state_param: Option<String>,
    ) -> Result<PendingAuthorization, OAuthError> {
        if code_challenge_method != "S256" || code_challenge.len() < 32 {
            return Err(OAuthError::InvalidRequest(
                "PKCE S256 code_challenge is mandatory",
            ));
        }

        let mut guard = self.state.write().unwrap_or_else(|e| e.into_inner());
        let Some(client) = guard.clients.get(client_id).cloned() else {
            return Err(OAuthError::InvalidClient("unknown client_id"));
        };
        if !client.redirect_uris.iter().any(|u| u == redirect_uri) {
            return Err(OAuthError::InvalidRequest(
                "redirect_uri does not match registered client",
            ));
        }

        let mut scopes = OAuthScope::parse_space_separated(requested_scope_str);
        if scopes.is_empty() {
            scopes.push(OAuthScope::PrismRead);
        }

        let pending = PendingAuthorization {
            request_id: format!("authreq_{}", generate_random_hex(16)),
            client_id: client.client_id,
            client_name: client.client_name,
            redirect_uri: redirect_uri.to_owned(),
            requested_scopes: scopes,
            code_challenge: code_challenge.to_owned(),
            state: state_param,
            created_at: Instant::now(),
        };
        guard
            .pending_auths
            .insert(pending.request_id.clone(), pending.clone());
        Ok(pending)
    }

    /// Approves a pending authorization after native user consent and issues a 60s single-use code.
    pub fn approve_authorization(
        &self,
        request_id: &str,
        approved_scopes: Vec<OAuthScope>,
    ) -> Result<(String, String, Option<String>), OAuthError> {
        let mut guard = self.state.write().unwrap_or_else(|e| e.into_inner());
        let Some(pending) = guard.pending_auths.remove(request_id) else {
            return Err(OAuthError::InvalidGrant(
                "unknown or expired authorization request",
            ));
        };
        if pending.created_at.elapsed() > Duration::from_secs(300) {
            return Err(OAuthError::InvalidGrant("authorization request timed out"));
        }
        let effective_scopes = if approved_scopes.is_empty() {
            vec![OAuthScope::PrismRead]
        } else {
            approved_scopes
        };

        let code = format!("prism_code_{}", generate_random_hex(24));
        guard.auth_codes.insert(
            code.clone(),
            IssuedAuthCode {
                client_id: pending.client_id,
                redirect_uri: pending.redirect_uri.clone(),
                scopes: effective_scopes,
                code_challenge: pending.code_challenge,
                expires_at: Instant::now() + Duration::from_secs(AUTH_CODE_TTL_SECS),
            },
        );
        Ok((code, pending.redirect_uri, pending.state))
    }

    /// Denies a pending authorization request.
    pub fn deny_authorization(
        &self,
        request_id: &str,
    ) -> Result<(String, Option<String>), OAuthError> {
        let mut guard = self.state.write().unwrap_or_else(|e| e.into_inner());
        let Some(pending) = guard.pending_auths.remove(request_id) else {
            return Err(OAuthError::InvalidGrant("unknown authorization request"));
        };
        Ok((pending.redirect_uri, pending.state))
    }

    /// Exchanges a single-use authorization code + PKCE `code_verifier` for access & refresh tokens.
    pub fn exchange_code_for_token(
        &self,
        client_id: &str,
        code: &str,
        redirect_uri: &str,
        code_verifier: &str,
    ) -> Result<OAuthTokenResponse, OAuthError> {
        let mut guard = self.state.write().unwrap_or_else(|e| e.into_inner());
        let Some(entry) = guard.auth_codes.remove(code) else {
            return Err(OAuthError::InvalidGrant(
                "invalid or already-used authorization code",
            ));
        };
        if Instant::now() > entry.expires_at {
            return Err(OAuthError::InvalidGrant("authorization code expired"));
        }
        if entry.client_id != client_id || entry.redirect_uri != redirect_uri {
            return Err(OAuthError::InvalidGrant(
                "client_id or redirect_uri mismatch",
            ));
        }
        if !verify_pkce_s256(code_verifier, &entry.code_challenge) {
            return Err(OAuthError::InvalidGrant("PKCE S256 verification failed"));
        }

        let record = self.issue_token_pair(entry.client_id, entry.scopes);
        let resp = self.format_token_response(&record);
        guard.tokens.push(record);
        self.persist_state_locked(&guard);
        Ok(resp)
    }

    /// Rotates a valid refresh token into a fresh access + refresh token pair (single-use rotation).
    pub fn refresh_access_token(
        &self,
        client_id: &str,
        refresh_token: &str,
    ) -> Result<OAuthTokenResponse, OAuthError> {
        let mut guard = self.state.write().unwrap_or_else(|e| e.into_inner());
        let now_epoch = current_epoch_secs();
        let pos = guard.tokens.iter().position(|t| {
            t.client_id == client_id
                && constant_time_eq(t.refresh_token.as_bytes(), refresh_token.as_bytes())
        });
        let Some(idx) = pos else {
            return Err(OAuthError::InvalidGrant("invalid refresh token"));
        };
        let old = guard.tokens.remove(idx);
        if now_epoch >= old.refresh_expires_at_epoch_secs {
            self.persist_state_locked(&guard);
            return Err(OAuthError::InvalidGrant("refresh token expired"));
        }
        let next = self.issue_token_pair(old.client_id, old.scopes);
        let resp = self.format_token_response(&next);
        guard.tokens.push(next);
        self.persist_state_locked(&guard);
        Ok(resp)
    }

    /// Verifies `Authorization: Bearer <token>` in constant time and enforces sliding-window rate limit.
    pub fn verify_bearer_authorization(
        &self,
        auth_header: &str,
    ) -> Result<VerifiedRemoteSession, OAuthError> {
        let Some(presented) = auth_header.strip_prefix("Bearer ") else {
            return Err(OAuthError::InvalidGrant("missing Bearer prefix"));
        };
        let presented = presented.trim();
        if presented.is_empty() {
            return Err(OAuthError::InvalidGrant("empty Bearer token"));
        }

        let mut guard = self.state.write().unwrap_or_else(|e| e.into_inner());
        let now = Instant::now();
        let now_epoch = current_epoch_secs();

        let before_len = guard.tokens.len();
        guard
            .tokens
            .retain(|t| t.refresh_expires_at_epoch_secs > now_epoch);
        if guard.tokens.len() != before_len {
            self.persist_state_locked(&guard);
        }
        let cutoff = now.checked_sub(Duration::from_secs(60)).unwrap_or(now);
        while let Some(&front) = guard.rate_window.front() {
            if front < cutoff {
                guard.rate_window.pop_front();
            } else {
                break;
            }
        }

        let matched = guard
            .tokens
            .iter()
            .find(|t| {
                t.access_expires_at_epoch_secs > now_epoch
                    && constant_time_eq(t.access_token.as_bytes(), presented.as_bytes())
            })
            .map(|t| (t.client_id.clone(), t.scopes.clone()));

        let Some((client_id, scopes)) = matched else {
            return Err(OAuthError::InvalidGrant("invalid or expired access token"));
        };

        if guard.rate_window.len() >= self.config.rate_limit_per_minute {
            return Err(OAuthError::RateLimited);
        }
        guard.rate_window.push_back(now);

        Ok(VerifiedRemoteSession { client_id, scopes })
    }

    /// Revokes a specific access or refresh token.
    pub fn revoke_token(&self, token: &str) -> bool {
        let mut guard = self.state.write().unwrap_or_else(|e| e.into_inner());
        let before = guard.tokens.len();
        guard.tokens.retain(|t| {
            !constant_time_eq(t.access_token.as_bytes(), token.as_bytes())
                && !constant_time_eq(t.refresh_token.as_bytes(), token.as_bytes())
        });
        let removed = guard.tokens.len() < before;
        if removed {
            self.persist_state_locked(&guard);
        }
        removed
    }

    /// Global Kill Switch: immediately revokes ALL active remote tokens, clients, pending auth codes,
    /// and deletes any persisted `0o600` OAuth state file from disk.
    pub fn revoke_all(&self) -> usize {
        let mut guard = self.state.write().unwrap_or_else(|e| e.into_inner());
        let count = guard.tokens.len();
        guard.tokens.clear();
        guard.clients.clear();
        guard.auth_codes.clear();
        guard.pending_auths.clear();
        if let Some(ref path) = self.config.state_file_path {
            let _ = fs::remove_file(path);
        }
        count
    }

    pub fn active_session_count(&self) -> usize {
        let guard = self.state.read().unwrap_or_else(|e| e.into_inner());
        let now_epoch = current_epoch_secs();
        guard
            .tokens
            .iter()
            .filter(|t| t.access_expires_at_epoch_secs > now_epoch)
            .count()
    }

    fn issue_token_pair(&self, client_id: String, scopes: Vec<OAuthScope>) -> IssuedTokenRecord {
        let now_epoch = current_epoch_secs();
        IssuedTokenRecord {
            access_token: format!("prism_at_{}", generate_random_hex(32)),
            refresh_token: format!("prism_rt_{}", generate_random_hex(32)),
            client_id,
            scopes,
            access_expires_at_epoch_secs: now_epoch
                .saturating_add(self.config.access_token_ttl.as_secs().max(1)),
            refresh_expires_at_epoch_secs: now_epoch
                .saturating_add(self.config.refresh_token_ttl.as_secs().max(1)),
        }
    }

    fn format_token_response(&self, record: &IssuedTokenRecord) -> OAuthTokenResponse {
        let scope = record
            .scopes
            .iter()
            .map(OAuthScope::as_str)
            .collect::<Vec<_>>()
            .join(" ");
        OAuthTokenResponse {
            access_token: record.access_token.clone(),
            token_type: "Bearer".to_owned(),
            expires_in: self.config.access_token_ttl.as_secs(),
            refresh_token: record.refresh_token.clone(),
            scope,
        }
    }
}

fn is_safe_redirect_uri(raw: &str) -> bool {
    let Ok(parsed) = Url::parse(raw.trim()) else {
        return false;
    };
    if !parsed.username().is_empty() || parsed.password().is_some() || parsed.fragment().is_some() {
        return false;
    }
    match parsed.scheme() {
        "https" => parsed.host_str().is_some(),
        "http" => matches!(parsed.host_str(), Some("127.0.0.1") | Some("localhost")),
        _ => false,
    }
}

fn generate_random_hex(byte_count: usize) -> String {
    let mut bytes = vec![0u8; byte_count];
    rand::rngs::OsRng.fill_bytes(&mut bytes);
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn load_persisted_oauth_state(
    path: &Path,
    expected_public_host: &str,
    expected_base_path: &str,
) -> Option<PersistedOAuthState> {
    let pre_meta = fs::symlink_metadata(path).ok()?;
    if pre_meta.file_type().is_symlink() || !pre_meta.file_type().is_file() {
        return None;
    }

    let mut opts = OpenOptions::new();
    opts.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        #[cfg(target_os = "macos")]
        let flags = 0x0100 | 0x0004; // O_NOFOLLOW | O_NONBLOCK
        #[cfg(all(target_os = "linux", any(target_arch = "aarch64", target_arch = "arm")))]
        let flags = 0o100000 | 0o4000;
        #[cfg(all(
            target_os = "linux",
            not(any(target_arch = "aarch64", target_arch = "arm"))
        ))]
        let flags = 0o400000 | 0o4000;
        #[cfg(not(any(target_os = "macos", target_os = "linux")))]
        let flags = 0;
        if flags != 0 {
            opts.custom_flags(flags);
        }
    }

    let mut file = opts.open(path).ok()?;
    let meta = file.metadata().ok()?;
    if !meta.file_type().is_file() || meta.len() > MAX_OAUTH_STATE_FILE_BYTES {
        return None;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if (meta.permissions().mode() & 0o777) != crate::token::TOKEN_FILE_MODE {
            return None;
        }
    }

    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes).ok()?;
    let parsed: PersistedOAuthState = serde_json::from_slice(&bytes).ok()?;
    if parsed.version != OAUTH_STATE_SCHEMA_VERSION {
        return None;
    }
    if !parsed
        .allowed_public_host
        .eq_ignore_ascii_case(expected_public_host)
        || parsed.public_base_path != expected_base_path
    {
        return None;
    }
    Some(parsed)
}

fn write_persisted_oauth_state(path: &Path, state: &PersistedOAuthState) -> std::io::Result<()> {
    if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
        fs::create_dir_all(parent)?;
    }
    let bytes = serde_json::to_vec(state).map_err(std::io::Error::other)?;
    let tmp_name = format!(
        ".{}.tmp.{}",
        path.file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("remote-oauth"),
        generate_random_hex(8)
    );
    let tmp_path = path.with_file_name(tmp_name);

    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(crate::token::TOKEN_FILE_MODE);
        #[cfg(target_os = "macos")]
        let flags = 0x0100; // O_NOFOLLOW
        #[cfg(all(target_os = "linux", any(target_arch = "aarch64", target_arch = "arm")))]
        let flags = 0o100000;
        #[cfg(all(
            target_os = "linux",
            not(any(target_arch = "aarch64", target_arch = "arm"))
        ))]
        let flags = 0o400000;
        #[cfg(not(any(target_os = "macos", target_os = "linux")))]
        let flags = 0;
        if flags != 0 {
            opts.custom_flags(flags);
        }
    }

    let mut file = opts.open(&tmp_path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        file.set_permissions(fs::Permissions::from_mode(crate::token::TOKEN_FILE_MODE))?;
    }
    if let Err(err) = file.write_all(&bytes).and_then(|_| file.sync_all()) {
        let _ = fs::remove_file(&tmp_path);
        return Err(err);
    }
    drop(file);
    if let Err(err) = fs::rename(&tmp_path, path) {
        let _ = fs::remove_file(&tmp_path);
        return Err(err);
    }
    Ok(())
}

// ============================================================================
// Pure-Rust RFC 7636 PKCE S256 (FIPS 180-4 SHA-256 + Base64URL No-Pad)
// ============================================================================

/// Computes `BASE64URL-ENCODE(SHA256(ASCII(code_verifier)))` and compares in constant time.
pub fn verify_pkce_s256(code_verifier: &str, expected_challenge: &str) -> bool {
    if code_verifier.len() < 43 || code_verifier.len() > 128 {
        return false;
    }
    let digest = sha256(code_verifier.as_bytes());
    let computed = base64url_encode_no_pad(&digest);
    constant_time_eq(computed.as_bytes(), expected_challenge.as_bytes())
}

pub fn pkce_s256_challenge(code_verifier: &str) -> String {
    base64url_encode_no_pad(&sha256(code_verifier.as_bytes()))
}

fn base64url_encode_no_pad(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::with_capacity((input.len() * 4).div_ceil(3));
    let mut i = 0;
    while i + 3 <= input.len() {
        let n = ((input[i] as u32) << 16) | ((input[i + 1] as u32) << 8) | (input[i + 2] as u32);
        out.push(TABLE[((n >> 18) & 0x3F) as usize] as char);
        out.push(TABLE[((n >> 12) & 0x3F) as usize] as char);
        out.push(TABLE[((n >> 6) & 0x3F) as usize] as char);
        out.push(TABLE[(n & 0x3F) as usize] as char);
        i += 3;
    }
    let rem = input.len() - i;
    if rem == 1 {
        let n = (input[i] as u32) << 16;
        out.push(TABLE[((n >> 18) & 0x3F) as usize] as char);
        out.push(TABLE[((n >> 12) & 0x3F) as usize] as char);
    } else if rem == 2 {
        let n = ((input[i] as u32) << 16) | ((input[i + 1] as u32) << 8);
        out.push(TABLE[((n >> 18) & 0x3F) as usize] as char);
        out.push(TABLE[((n >> 12) & 0x3F) as usize] as char);
        out.push(TABLE[((n >> 6) & 0x3F) as usize] as char);
    }
    out
}

/// Standard FIPS 180-4 SHA-256 implementation (zero external dependencies).
fn sha256(data: &[u8]) -> [u8; 32] {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];

    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];

    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut padded = data.to_vec();
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in padded.chunks_exact(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[i * 4],
                chunk[i * 4 + 1],
                chunk[i * 4 + 2],
                chunk[i * 4 + 3],
            ]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }

        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }

        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }

    let mut out = [0u8; 32];
    for (idx, word) in h.iter().enumerate() {
        out[idx * 4..idx * 4 + 4].copy_from_slice(&word.to_be_bytes());
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pkce_s256_matches_rfc7636_test_vector() {
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
        let expected = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM";
        assert_eq!(pkce_s256_challenge(verifier), expected);
        assert!(verify_pkce_s256(verifier, expected));
        assert!(!verify_pkce_s256(
            "wrong_verifier_of_sufficient_length_01234567890",
            expected
        ));
    }

    #[test]
    fn public_hostname_allowlist_rejects_wildcards_ips_and_foreign_hosts() {
        let good_host = ["prism-demo", "prism", "test"].join(".");
        let wild_host = ["*", "prism", "test"].join(".");
        let foreign_host = ["other", "prism", "test"].join(".");
        assert!(validate_public_hostname(&good_host));
        assert!(!validate_public_hostname(&wild_host));
        assert!(!validate_public_hostname("127.0.0.1"));
        assert!(!validate_public_hostname("localhost"));
        assert!(!validate_public_hostname(&format!("{good_host}:443")));

        assert!(validate_host_header_with_remote(
            std::slice::from_ref(&good_host),
            49200,
            Some(&good_host)
        ));
        assert!(!validate_host_header_with_remote(
            &[foreign_host],
            49200,
            Some(&good_host)
        ));
        assert!(!validate_host_header_with_remote(&[good_host], 49200, None));
    }

    #[test]
    fn oauth_full_flow_scope_isolation_rotation_and_kill_switch() {
        let tunnel_host = ["prism-demo", "prism", "test"].join(".");
        let cfg = RemoteMcpOAuthConfig::new(tunnel_host).expect("valid host");
        let mgr = RemoteOAuthManager::new(cfg);

        let sep = "://";
        let client_host = ["client", "prism", "test"].join(".");
        let redirect = format!("{HTTPS_SCHEME}{sep}{client_host}/callback");
        let client = mgr
            .register_client("Claude Web", vec![redirect.clone()])
            .expect("register client");

        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
        let challenge = pkce_s256_challenge(verifier);

        let pending = mgr
            .create_pending_authorization(
                &client.client_id,
                &redirect,
                "prism:read prism:act",
                &challenge,
                "S256",
                Some("xyz".to_owned()),
            )
            .expect("pending auth");

        let (code, _, _) = mgr
            .approve_authorization(&pending.request_id, vec![OAuthScope::PrismRead])
            .expect("approve");

        let tok = mgr
            .exchange_code_for_token(&client.client_id, &code, &redirect, verifier)
            .expect("exchange");

        let session = mgr
            .verify_bearer_authorization(&format!("Bearer {}", tok.access_token))
            .expect("verify bearer");
        assert!(session.allows_tool("prism_list_targets"));
        assert!(session.allows_tool("prism_read_page"));
        assert!(!session.allows_tool("prism_act"));
        assert!(!session.allows_tool("prism_run_dsl"));

        let rotated = mgr
            .refresh_access_token(&client.client_id, &tok.refresh_token)
            .expect("refresh");
        assert!(mgr
            .refresh_access_token(&client.client_id, &tok.refresh_token)
            .is_err());

        assert_eq!(mgr.revoke_all(), 1);
        assert!(mgr
            .verify_bearer_authorization(&format!("Bearer {}", rotated.access_token))
            .is_err());
    }

    #[test]
    fn oauth_persists_across_restarts_for_fixed_domain_and_wipes_on_kill_switch() {
        let dir =
            std::env::temp_dir().join(format!("prism-oauth-persist-{}", generate_random_hex(8)));
        fs::create_dir_all(&dir).expect("mkdir");
        let state_path = dir.join("remote-oauth-state.json");

        let fixed_host = ["mcp", "prism-fixed", "test"].join(".");
        let sep = "://";
        let redirect = format!("{HTTPS_SCHEME}{sep}chatgpt.com/connector_platform_oauth_redirect");
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
        let challenge = pkce_s256_challenge(verifier);

        let (client_id, initial_access, initial_refresh) = {
            let cfg = RemoteMcpOAuthConfig::new(&fixed_host)
                .expect("valid host")
                .with_state_file_path(&state_path);
            let mgr = RemoteOAuthManager::new(cfg);
            let client = mgr
                .register_client("ChatGPT", vec![redirect.clone()])
                .expect("register");
            let pending = mgr
                .create_pending_authorization(
                    &client.client_id,
                    &redirect,
                    "prism:read prism:act",
                    &challenge,
                    "S256",
                    None,
                )
                .expect("pending");
            let (code, _, _) = mgr
                .approve_authorization(
                    &pending.request_id,
                    vec![OAuthScope::PrismRead, OAuthScope::PrismAct],
                )
                .expect("approve");
            let tok = mgr
                .exchange_code_for_token(&client.client_id, &code, &redirect, verifier)
                .expect("exchange");
            (client.client_id, tok.access_token, tok.refresh_token)
        };

        assert!(state_path.is_file());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&state_path)
                .expect("meta")
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(mode, 0o600);
        }

        // Simulate full server restart bound to the same fixed domain: existing token & refresh work seamlessly.
        {
            let cfg = RemoteMcpOAuthConfig::new(&fixed_host)
                .expect("valid host")
                .with_state_file_path(&state_path);
            let restarted = RemoteOAuthManager::new(cfg);
            let session = restarted
                .verify_bearer_authorization(&format!("Bearer {initial_access}"))
                .expect("access token survives restart");
            assert!(session.allows_tool("prism_list_targets"));
            assert!(session.allows_tool("prism_act"));

            let rotated = restarted
                .refresh_access_token(&client_id, &initial_refresh)
                .expect("refresh token survives restart");
            assert!(restarted
                .verify_bearer_authorization(&format!("Bearer {}", rotated.access_token))
                .is_ok());

            // Kill switch removes state file and revokes all tokens.
            assert_eq!(restarted.revoke_all(), 1);
            assert!(!state_path.exists());
        }

        let _ = fs::remove_dir_all(&dir);
    }
}
