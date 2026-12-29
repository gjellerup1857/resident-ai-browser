//! Authenticated Session Bridge client forwarding MCP operations to a live running `Prism.app`
//! browser instance over loopback HTTP (`127.0.0.1` only) with `0o600` bearer token isolation,
//! while gracefully falling back to the local [`PrismBackend`] when no live app is running.
//!
//! # Security Invariants
//! - Only connects to verified loopback (`127.0.0.1` / `localhost`) endpoints.
//! - Rejects symlinks and non-`0o600` discovery files (`~/.prism/session_bridge.json`).
//! - Never accesses or forwards raw passwords or cookie databases; Zero-AI and Red-tier
//!   rejections from the live browser are propagated verbatim and NEVER bypassed via fallback.

use std::fmt;
use std::fs::{self, OpenOptions};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{IpAddr, Ipv4Addr, SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use url::Url;

use crate::error::{McpBackendError, McpErrorCode, ToolErrorPayload};
use crate::extensions::{
    sanitize_console_and_errors_output, sanitize_console_output, sanitize_network_output,
    CaptureScreenshotInput, CaptureScreenshotOutput, DebugConsoleInput, DebugConsoleOutput,
    DebugNetworkInput, DebugNetworkOutput, EditorWriteInput, EditorWriteOutput,
    NoopExtensionBackend, OpenTabInput, OpenTabOutput, PrismExtensionBackend,
    ReadConsoleAndErrorsInput, ReadConsoleAndErrorsOutput, ScreenshotViewportInput,
    ScreenshotViewportOutput, SubscribeDomInput, WaitForInput, WaitForOutput,
};
use crate::protocol::is_current_request_remote;
use crate::subscriptions::DomSubscriptionSpec;
#[cfg(not(unix))]
use crate::token::verify_token_file_permissions;
use crate::types::{
    ActInput, ActOutput, ListTargetsOutput, PrismBackend, ReadPageInput, ReadPageOutput,
    RunDslInput, RunDslOutput, ShieldsControlInput, ShieldsControlOutput, SidePanelControlInput,
    SidePanelControlOutput,
};

/// Environment variable pointing directly to a live `Prism.app` loopback session bridge URL.
pub const ENV_SESSION_BRIDGE_URL: &str = "PRISM_SESSION_BRIDGE_URL";
/// Environment variable supplying the bearer token when `PRISM_SESSION_BRIDGE_URL` is set.
pub const ENV_SESSION_BRIDGE_TOKEN: &str = "PRISM_SESSION_BRIDGE_TOKEN";
/// Environment variable overriding the default `~/.prism/session_bridge.json` discovery file path.
pub const ENV_SESSION_BRIDGE_FILE: &str = "PRISM_SESSION_BRIDGE_FILE";

const DEFAULT_CONNECT_TIMEOUT: Duration = Duration::from_millis(1500);
const DEFAULT_READ_TIMEOUT: Duration = Duration::from_secs(15);
const DEFAULT_WRITE_TIMEOUT: Duration = Duration::from_secs(5);
const MAX_BRIDGE_RESPONSE_BYTES: usize = 16 * 1024 * 1024;
const MAX_BRIDGE_FILE_BYTES: u64 = 64 * 1024;

/// Verified loopback endpoint + bearer token for a live `Prism.app` session bridge.
#[derive(Clone)]
pub struct SessionBridgeEndpoint {
    addr: SocketAddr,
    host_header: String,
    base_path: String,
    token: String,
}

impl fmt::Debug for SessionBridgeEndpoint {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SessionBridgeEndpoint")
            .field("addr", &self.addr)
            .field("host_header", &self.host_header)
            .field("base_path", &self.base_path)
            .field("token", &"[REDACTED]")
            .finish()
    }
}

impl SessionBridgeEndpoint {
    /// Parses and validates a loopback-only HTTP bridge URL and bearer token.
    pub fn new(raw_url: &str, raw_token: &str) -> Result<Self, String> {
        let token = raw_token.trim();
        if token.is_empty()
            || token
                .bytes()
                .any(|b| b.is_ascii_whitespace() || b.is_ascii_control())
        {
            return Err(
                "session bridge bearer token must be non-empty without whitespace or control chars"
                    .to_owned(),
            );
        }

        let trimmed_url = raw_url.trim();
        let url_with_scheme = if trimmed_url.starts_with("http://") {
            trimmed_url.to_owned()
        } else if trimmed_url.starts_with("https://") {
            return Err("session bridge expects local loopback http://127.0.0.1:<port>".to_owned());
        } else if trimmed_url.starts_with("127.0.0.1:") || trimmed_url.starts_with("localhost:") {
            format!("http://{trimmed_url}")
        } else {
            return Err(format!(
                "session bridge URL must target loopback 127.0.0.1 or localhost, got '{trimmed_url}'"
            ));
        };

        let parsed = Url::parse(&url_with_scheme)
            .map_err(|err| format!("invalid session bridge URL '{trimmed_url}': {err}"))?;

        if parsed.scheme() != "http" {
            return Err("session bridge URL must use http scheme".to_owned());
        }
        if !parsed.username().is_empty() || parsed.password().is_some() {
            return Err("session bridge URL must not contain userinfo".to_owned());
        }
        if parsed.query().is_some() || parsed.fragment().is_some() {
            return Err("session bridge URL must not contain query or fragment".to_owned());
        }

        let host = parsed
            .host_str()
            .ok_or_else(|| "session bridge URL missing host".to_owned())?;
        if !matches!(host, "127.0.0.1" | "localhost") {
            return Err(format!(
                "session bridge URL forbidden non-loopback host '{host}'"
            ));
        }

        let port = parsed
            .port()
            .ok_or_else(|| "session bridge URL must specify an explicit TCP port".to_owned())?;
        let addr = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port);
        let base_path = parsed.path().trim_end_matches('/').to_owned();

        Ok(Self {
            addr,
            host_header: format!("127.0.0.1:{port}"),
            base_path,
            token: token.to_owned(),
        })
    }

    /// Bound loopback socket address (`127.0.0.1:<port>`).
    pub fn addr(&self) -> SocketAddr {
        self.addr
    }
}

#[derive(Debug, Deserialize)]
struct SessionBridgeFilePayload {
    #[serde(alias = "endpoint", alias = "bind_addr", alias = "bindAddr")]
    url: String,
    #[serde(alias = "bearer_token", alias = "bearerToken")]
    token: String,
}

/// Configuration controlling how [`AuthenticatedSessionBridgeClient`] discovers a live `Prism.app`.
#[derive(Debug, Clone, Default)]
pub struct SessionBridgeDiscoveryConfig {
    /// Explicit path to a `0o600` JSON discovery file (defaults to `~/.prism/session_bridge.json`).
    pub bridge_file_path: Option<PathBuf>,
    /// Whether environment variables (`PRISM_SESSION_BRIDGE_*`) may be consulted (default: `true`).
    pub allow_env: bool,
}

impl SessionBridgeDiscoveryConfig {
    /// Standard discovery configuration checking env vars and `~/.prism/session_bridge.json`.
    pub fn standard() -> Self {
        Self {
            bridge_file_path: default_session_bridge_file_path(),
            allow_env: true,
        }
    }

    /// Discovery configuration bound strictly to a specific `0o600` file (ideal for tests).
    pub fn from_file(path: impl Into<PathBuf>) -> Self {
        Self {
            bridge_file_path: Some(path.into()),
            allow_env: false,
        }
    }
}

/// Returns the default `0o600` session bridge discovery file path (`~/.prism/session_bridge.json`).
pub fn default_session_bridge_file_path() -> Option<PathBuf> {
    std::env::var_os("HOME")
        .filter(|h| !h.is_empty())
        .map(|home| {
            PathBuf::from(home)
                .join(".prism")
                .join("session_bridge.json")
        })
}

/// Loads and validates a `0o600` session bridge JSON file (`{"url":"http://127.0.0.1:<port>","token":"..."}`).
pub fn load_session_bridge_file(path: &Path) -> Result<SessionBridgeEndpoint, String> {
    let pre_meta = fs::symlink_metadata(path).map_err(|err| {
        format!(
            "failed to stat session bridge file '{}': {err}",
            path.display()
        )
    })?;
    if pre_meta.file_type().is_symlink() {
        return Err(format!(
            "refusing to read session bridge symlink '{}'",
            path.display()
        ));
    }

    let mut opts = OpenOptions::new();
    opts.read(true);
    #[cfg(target_os = "macos")]
    {
        use std::os::unix::fs::OpenOptionsExt;
        // O_NOFOLLOW on macOS closes the stat-to-open symlink TOCTOU window.
        opts.custom_flags(0x0100);
    }

    let mut file = opts.open(path).map_err(|err| {
        format!(
            "failed to open session bridge file '{}': {err}",
            path.display()
        )
    })?;

    let meta = file.metadata().map_err(|err| {
        format!(
            "failed to inspect session bridge file '{}': {err}",
            path.display()
        )
    })?;
    if !meta.file_type().is_file() {
        return Err(format!(
            "session bridge path '{}' is not a regular file",
            path.display()
        ));
    }
    if meta.len() > MAX_BRIDGE_FILE_BYTES {
        return Err(format!(
            "session bridge file '{}' exceeds maximum size ({MAX_BRIDGE_FILE_BYTES} bytes)",
            path.display()
        ));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let actual_mode = meta.permissions().mode() & 0o777;
        if actual_mode != crate::token::TOKEN_FILE_MODE {
            return Err(format!(
                "token file permission verification failed for {}: expected 0600, got {actual_mode:04o}",
                path.display()
            ));
        }
    }
    #[cfg(not(unix))]
    {
        verify_token_file_permissions(path).map_err(|err| err.to_string())?;
    }

    let mut raw = String::new();
    Read::by_ref(&mut file)
        .take(MAX_BRIDGE_FILE_BYTES + 1)
        .read_to_string(&mut raw)
        .map_err(|err| {
            format!(
                "failed to read session bridge file '{}': {err}",
                path.display()
            )
        })?;
    if raw.len() as u64 > MAX_BRIDGE_FILE_BYTES {
        return Err(format!(
            "session bridge file '{}' exceeds maximum size ({MAX_BRIDGE_FILE_BYTES} bytes)",
            path.display()
        ));
    }
    let payload: SessionBridgeFilePayload = serde_json::from_str(&raw)
        .map_err(|err| format!("invalid session bridge JSON '{}': {err}", path.display()))?;
    SessionBridgeEndpoint::new(&payload.url, &payload.token)
}

/// Outcome error distinguishing unreachable/absent live browser bridge from explicit security/domain rejections.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BridgeCallError {
    /// Live `Prism.app` bridge is not running or unreachable -> safe to fall back to local engine.
    Unavailable(String),
    /// Live `Prism.app` explicitly rejected the request (e.g. Zero-AI or Red-tier denial) -> MUST NOT fall back.
    Backend(McpBackendError),
}

/// Local loopback authenticated HTTP client communicating with a running `Prism.app` session bridge.
#[derive(Debug, Clone)]
pub struct AuthenticatedSessionBridgeClient {
    fixed_endpoint: Option<SessionBridgeEndpoint>,
    discovery: SessionBridgeDiscoveryConfig,
    connect_timeout: Duration,
    read_timeout: Duration,
    write_timeout: Duration,
}

impl AuthenticatedSessionBridgeClient {
    /// Creates a client pinned to an explicit verified [`SessionBridgeEndpoint`].
    pub fn from_endpoint(endpoint: SessionBridgeEndpoint) -> Self {
        Self {
            fixed_endpoint: Some(endpoint),
            discovery: SessionBridgeDiscoveryConfig::default(),
            connect_timeout: DEFAULT_CONNECT_TIMEOUT,
            read_timeout: DEFAULT_READ_TIMEOUT,
            write_timeout: DEFAULT_WRITE_TIMEOUT,
        }
    }

    /// Creates a client that dynamically discovers a live `Prism.app` bridge using `discovery`.
    pub fn with_discovery(discovery: SessionBridgeDiscoveryConfig) -> Self {
        Self {
            fixed_endpoint: None,
            discovery,
            connect_timeout: DEFAULT_CONNECT_TIMEOUT,
            read_timeout: DEFAULT_READ_TIMEOUT,
            write_timeout: DEFAULT_WRITE_TIMEOUT,
        }
    }

    /// Overrides the socket connect and read timeouts.
    pub fn with_timeouts(mut self, connect_timeout: Duration, read_timeout: Duration) -> Self {
        self.connect_timeout = connect_timeout;
        self.read_timeout = read_timeout;
        self
    }

    /// Resolves the active session bridge endpoint (if any).
    pub fn resolve_endpoint(&self) -> Result<SessionBridgeEndpoint, BridgeCallError> {
        if let Some(ref ep) = self.fixed_endpoint {
            return Ok(ep.clone());
        }

        if self.discovery.allow_env {
            if let Ok(raw_url) = std::env::var(ENV_SESSION_BRIDGE_URL) {
                if !raw_url.trim().is_empty() {
                    let token = std::env::var(ENV_SESSION_BRIDGE_TOKEN).unwrap_or_default();
                    return SessionBridgeEndpoint::new(&raw_url, &token)
                        .map_err(BridgeCallError::Unavailable);
                }
            }
            if let Ok(raw_file) = std::env::var(ENV_SESSION_BRIDGE_FILE) {
                if !raw_file.trim().is_empty() {
                    let path = PathBuf::from(raw_file);
                    return load_session_bridge_file(&path).map_err(BridgeCallError::Unavailable);
                }
            }
        }

        let Some(ref path) = self.discovery.bridge_file_path else {
            return Err(BridgeCallError::Unavailable(
                "no session bridge discovery file configured".to_owned(),
            ));
        };
        if !path.exists() {
            return Err(BridgeCallError::Unavailable(format!(
                "session bridge file not present at {}",
                path.display()
            )));
        }

        load_session_bridge_file(path).map_err(BridgeCallError::Unavailable)
    }

    fn post_json<Req: Serialize, Resp: DeserializeOwned>(
        &self,
        action: &str,
        payload: &Req,
    ) -> Result<Resp, BridgeCallError> {
        self.post_json_with_read_timeout(action, payload, self.read_timeout)
    }

    fn post_json_with_read_timeout<Req: Serialize, Resp: DeserializeOwned>(
        &self,
        action: &str,
        payload: &Req,
        read_timeout: Duration,
    ) -> Result<Resp, BridgeCallError> {
        let endpoint = self.resolve_endpoint()?;
        let body = serde_json::to_vec(payload).map_err(|err| {
            BridgeCallError::Backend(McpBackendError::Internal(format!(
                "failed to encode bridge request '{action}': {err}"
            )))
        })?;

        let mut stream =
            TcpStream::connect_timeout(&endpoint.addr, self.connect_timeout).map_err(|err| {
                BridgeCallError::Unavailable(format!(
                    "failed to connect to session bridge {}: {err}",
                    endpoint.addr
                ))
            })?;
        let _ = stream.set_read_timeout(Some(read_timeout));
        let _ = stream.set_write_timeout(Some(self.write_timeout));

        let request_source = if is_current_request_remote() {
            "remote"
        } else {
            "local"
        };
        let path = format!("{}/bridge/v1/{action}", endpoint.base_path);
        let request_head = format!(
            "POST {path} HTTP/1.1\r\n\
             Host: {}\r\n\
             Authorization: Bearer {}\r\n\
             X-Prism-Request-Source: {request_source}\r\n\
             Content-Type: application/json\r\n\
             Accept: application/json\r\n\
             Content-Length: {}\r\n\
             Connection: close\r\n\r\n",
            endpoint.host_header,
            endpoint.token,
            body.len()
        );

        stream
            .write_all(request_head.as_bytes())
            .and_then(|_| stream.write_all(&body))
            .and_then(|_| stream.flush())
            .map_err(|err| {
                BridgeCallError::Unavailable(format!("failed writing to session bridge: {err}"))
            })?;

        let (status, resp_body) = read_http_response(&mut stream)?;

        if (200..300).contains(&status) {
            // Check if the bridge returned a structured error payload inside a 200 wrapper.
            if let Ok(val) = serde_json::from_slice::<Value>(&resp_body) {
                if val.get("error_code").is_some() {
                    if let Ok(err_payload) = serde_json::from_value::<ToolErrorPayload>(val) {
                        return Err(BridgeCallError::Backend(backend_error_from_payload(
                            err_payload,
                        )));
                    }
                }
            }
            serde_json::from_slice::<Resp>(&resp_body).map_err(|err| {
                BridgeCallError::Backend(McpBackendError::Internal(format!(
                    "invalid JSON response from session bridge for '{action}': {err}"
                )))
            })
        } else if let Ok(err_payload) = serde_json::from_slice::<ToolErrorPayload>(&resp_body) {
            Err(BridgeCallError::Backend(backend_error_from_payload(
                err_payload,
            )))
        } else if status == 401 {
            Err(BridgeCallError::Unavailable(
                "session bridge authentication rejected (HTTP 401)".to_owned(),
            ))
        } else if status == 403 {
            let detail = String::from_utf8_lossy(&resp_body);
            Err(BridgeCallError::Backend(McpBackendError::Internal(
                format!("session bridge denied request with HTTP 403 for '{action}' (fail-closed): {detail}"),
            )))
        } else {
            let detail = String::from_utf8_lossy(&resp_body);
            Err(BridgeCallError::Backend(McpBackendError::Internal(
                format!("session bridge returned HTTP {status} for '{action}': {detail}"),
            )))
        }
    }

    pub fn list_targets(&self) -> Result<ListTargetsOutput, BridgeCallError> {
        self.post_json("list_targets", &json!({}))
    }

    pub fn read_page(&self, input: &ReadPageInput) -> Result<ReadPageOutput, BridgeCallError> {
        self.post_json("read_page", input)
    }

    pub fn act(&self, input: &ActInput) -> Result<ActOutput, BridgeCallError> {
        self.post_json("act", input)
    }

    pub fn sidepanel_control(
        &self,
        input: &SidePanelControlInput,
    ) -> Result<SidePanelControlOutput, BridgeCallError> {
        // CR-02 / SEC-01 fail-closed: never forward AI-read enablement to live Prism.app.
        input
            .ensure_mcp_allowed()
            .map_err(BridgeCallError::Backend)?;
        self.post_json("sidepanel_control", input)
    }

    pub fn shields_control(
        &self,
        input: &ShieldsControlInput,
    ) -> Result<ShieldsControlOutput, BridgeCallError> {
        self.post_json("shields_control", input)
    }

    pub fn run_dsl(&self, input: &RunDslInput) -> Result<RunDslOutput, BridgeCallError> {
        self.post_json("run_dsl", input)
    }

    pub fn debug_console(
        &self,
        input: &DebugConsoleInput,
    ) -> Result<DebugConsoleOutput, BridgeCallError> {
        let raw: DebugConsoleOutput = self.post_json("debug_console", input)?;
        Ok(sanitize_console_output(raw, input.level, input.limit))
    }

    pub fn debug_network(
        &self,
        input: &DebugNetworkInput,
    ) -> Result<DebugNetworkOutput, BridgeCallError> {
        let raw: DebugNetworkOutput = self.post_json("debug_network", input)?;
        Ok(sanitize_network_output(raw, input.failed_only, input.limit))
    }

    pub fn capture_screenshot(
        &self,
        input: &CaptureScreenshotInput,
    ) -> Result<CaptureScreenshotOutput, BridgeCallError> {
        self.post_json("capture_screenshot", input)
    }

    pub fn subscribe_dom(
        &self,
        input: &SubscribeDomInput,
    ) -> Result<DomSubscriptionSpec, BridgeCallError> {
        self.post_json("subscribe_dom", input)
    }

    pub fn unsubscribe_dom(&self, subscription_id: &str) -> Result<bool, BridgeCallError> {
        #[derive(Deserialize)]
        struct UnsubResp {
            removed: bool,
        }
        let resp: UnsubResp = self.post_json(
            "unsubscribe_dom",
            &json!({ "subscription_id": subscription_id }),
        )?;
        Ok(resp.removed)
    }

    pub fn editor_write(
        &self,
        input: &EditorWriteInput,
    ) -> Result<EditorWriteOutput, BridgeCallError> {
        let payload = json!({
            "target_id": input.target_id,
            "axtree_rev": input.axtree_rev,
            "node_id": input.node_id,
            "content": input.content,
            "mode": input.mode,
            "source_origin": input.source_origin,
            "is_remote_mcp": is_current_request_remote(),
        });
        self.post_json("editor_write", &payload)
    }

    pub fn wait_for(&self, input: &WaitForInput) -> Result<WaitForOutput, BridgeCallError> {
        let effective_timeout = self.read_timeout.max(Duration::from_millis(
            u64::from(input.timeout_ms).saturating_add(2000),
        ));
        self.post_json_with_read_timeout("wait_for", input, effective_timeout)
    }

    pub fn read_console_and_errors(
        &self,
        input: &ReadConsoleAndErrorsInput,
    ) -> Result<ReadConsoleAndErrorsOutput, BridgeCallError> {
        let raw: ReadConsoleAndErrorsOutput = self.post_json("read_console_and_errors", input)?;
        Ok(sanitize_console_and_errors_output(
            raw,
            input.include_warnings,
            input.limit,
        ))
    }

    pub fn screenshot_viewport(
        &self,
        input: &ScreenshotViewportInput,
    ) -> Result<ScreenshotViewportOutput, BridgeCallError> {
        self.post_json("screenshot_viewport", input)
    }

    pub fn open_tab(&self, input: &OpenTabInput) -> Result<OpenTabOutput, BridgeCallError> {
        self.post_json("open_tab", input)
    }
}

/// Hybrid backend combining a live [`AuthenticatedSessionBridgeClient`] (when `Prism.app` is
/// running) with a local [`PrismBackend`] fallback (`PrismEngine`).
///
/// Security invariant: Explicit backend errors from the live browser (`ERR_ZERO_AI_DOMAIN`,
/// `ERR_USER_REJECTED_RED_ACTION`, `ERR_TAINT_CROSS_ORIGIN`, etc.) are NEVER masked by fallback.
#[derive(Clone)]
pub struct HybridSessionBackend {
    bridge: AuthenticatedSessionBridgeClient,
    fallback: Arc<dyn PrismBackend>,
    fallback_ext: Arc<dyn PrismExtensionBackend>,
}

impl fmt::Debug for HybridSessionBackend {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("HybridSessionBackend")
            .field("bridge", &self.bridge)
            .finish()
    }
}

impl HybridSessionBackend {
    pub fn new(
        bridge: AuthenticatedSessionBridgeClient,
        fallback: Arc<dyn PrismBackend>,
        fallback_ext: Option<Arc<dyn PrismExtensionBackend>>,
    ) -> Self {
        Self {
            bridge,
            fallback,
            fallback_ext: fallback_ext.unwrap_or_else(|| Arc::new(NoopExtensionBackend)),
        }
    }

    fn route_with_input<I, T, FBridge, FFallback>(
        &self,
        input: I,
        bridge_call: FBridge,
        fallback_call: FFallback,
    ) -> Result<T, McpBackendError>
    where
        FBridge: FnOnce(&AuthenticatedSessionBridgeClient, &I) -> Result<T, BridgeCallError>,
        FFallback: FnOnce(I) -> Result<T, McpBackendError>,
    {
        match bridge_call(&self.bridge, &input) {
            Ok(val) => Ok(val),
            Err(BridgeCallError::Backend(err)) => Err(err),
            Err(BridgeCallError::Unavailable(reason)) => {
                tracing::debug!(
                    reason,
                    "session bridge unavailable; falling back to local backend"
                );
                fallback_call(input)
            }
        }
    }
}

impl PrismBackend for HybridSessionBackend {
    fn list_targets(&self) -> Result<ListTargetsOutput, McpBackendError> {
        self.route_with_input(
            (),
            |b, _| b.list_targets(),
            |_| self.fallback.list_targets(),
        )
    }

    fn read_page(&self, input: ReadPageInput) -> Result<ReadPageOutput, McpBackendError> {
        self.route_with_input(input, AuthenticatedSessionBridgeClient::read_page, |i| {
            self.fallback.read_page(i)
        })
    }

    fn act(&self, input: ActInput) -> Result<ActOutput, McpBackendError> {
        self.route_with_input(input, AuthenticatedSessionBridgeClient::act, |i| {
            self.fallback.act(i)
        })
    }

    fn sidepanel_control(
        &self,
        input: SidePanelControlInput,
    ) -> Result<SidePanelControlOutput, McpBackendError> {
        // CR-02 / SEC-01 fail-closed: block enabling Side Panel AI read before touching the live
        // Session Bridge or local fallback.
        input.ensure_mcp_allowed()?;
        self.route_with_input(
            input,
            AuthenticatedSessionBridgeClient::sidepanel_control,
            |i| self.fallback.sidepanel_control(i),
        )
    }

    fn shields_control(
        &self,
        input: ShieldsControlInput,
    ) -> Result<ShieldsControlOutput, McpBackendError> {
        self.route_with_input(
            input,
            AuthenticatedSessionBridgeClient::shields_control,
            |i| self.fallback.shields_control(i),
        )
    }

    fn run_dsl(&self, input: RunDslInput) -> Result<RunDslOutput, McpBackendError> {
        self.route_with_input(input, AuthenticatedSessionBridgeClient::run_dsl, |i| {
            self.fallback.run_dsl(i)
        })
    }
}

impl PrismExtensionBackend for HybridSessionBackend {
    fn debug_console(
        &self,
        input: DebugConsoleInput,
    ) -> Result<DebugConsoleOutput, McpBackendError> {
        self.route_with_input(
            input,
            AuthenticatedSessionBridgeClient::debug_console,
            |i| self.fallback_ext.debug_console(i),
        )
    }

    fn debug_network(
        &self,
        input: DebugNetworkInput,
    ) -> Result<DebugNetworkOutput, McpBackendError> {
        self.route_with_input(
            input,
            AuthenticatedSessionBridgeClient::debug_network,
            |i| self.fallback_ext.debug_network(i),
        )
    }

    fn capture_screenshot(
        &self,
        input: CaptureScreenshotInput,
    ) -> Result<CaptureScreenshotOutput, McpBackendError> {
        self.route_with_input(
            input,
            AuthenticatedSessionBridgeClient::capture_screenshot,
            |i| self.fallback_ext.capture_screenshot(i),
        )
    }

    fn subscribe_dom(
        &self,
        input: SubscribeDomInput,
    ) -> Result<Option<DomSubscriptionSpec>, McpBackendError> {
        self.route_with_input(
            input,
            |b, i| b.subscribe_dom(i).map(Some),
            |i| self.fallback_ext.subscribe_dom(i),
        )
    }

    fn unsubscribe_dom(&self, subscription_id: &str) -> Result<bool, McpBackendError> {
        self.route_with_input(
            subscription_id,
            |b, id| b.unsubscribe_dom(id),
            |id| self.fallback_ext.unsubscribe_dom(id),
        )
    }

    fn editor_write(&self, input: EditorWriteInput) -> Result<EditorWriteOutput, McpBackendError> {
        self.route_with_input(input, AuthenticatedSessionBridgeClient::editor_write, |i| {
            self.fallback_ext.editor_write(i)
        })
    }

    fn wait_for(&self, input: WaitForInput) -> Result<WaitForOutput, McpBackendError> {
        self.route_with_input(input, AuthenticatedSessionBridgeClient::wait_for, |i| {
            self.fallback_ext.wait_for(i)
        })
    }

    fn read_console_and_errors(
        &self,
        input: ReadConsoleAndErrorsInput,
    ) -> Result<ReadConsoleAndErrorsOutput, McpBackendError> {
        self.route_with_input(
            input,
            AuthenticatedSessionBridgeClient::read_console_and_errors,
            |i| self.fallback_ext.read_console_and_errors(i),
        )
    }

    fn screenshot_viewport(
        &self,
        input: ScreenshotViewportInput,
    ) -> Result<ScreenshotViewportOutput, McpBackendError> {
        self.route_with_input(
            input,
            AuthenticatedSessionBridgeClient::screenshot_viewport,
            |i| self.fallback_ext.screenshot_viewport(i),
        )
    }

    fn open_tab(&self, input: OpenTabInput) -> Result<OpenTabOutput, McpBackendError> {
        self.route_with_input(input, AuthenticatedSessionBridgeClient::open_tab, |i| {
            self.fallback_ext.open_tab(i)
        })
    }
}

fn backend_error_from_payload(payload: ToolErrorPayload) -> McpBackendError {
    match payload.error_code {
        McpErrorCode::ErrZeroAiDomain => McpBackendError::ZeroAiDomain(payload.message),
        McpErrorCode::ErrUserRejectedRedAction => {
            McpBackendError::UserRejectedRedAction(payload.message)
        }
        McpErrorCode::ErrStaleAxTreeRev => McpBackendError::StaleAxTreeRev(payload.message),
        McpErrorCode::ErrTaintCrossOrigin => McpBackendError::TaintCrossOrigin(payload.message),
        McpErrorCode::ErrSidePanelAiDisabled => {
            McpBackendError::SidePanelAiDisabled(payload.message)
        }
        McpErrorCode::ErrTargetNotFound => McpBackendError::TargetNotFound(payload.message),
        McpErrorCode::ErrDslStaticCheckFailed => {
            McpBackendError::DslStaticCheckFailed(payload.message)
        }
        McpErrorCode::ErrStepBudgetExceeded => McpBackendError::StepBudgetExceeded(payload.message),
        McpErrorCode::ErrInternal => McpBackendError::Internal(payload.message),
    }
}

fn read_http_response(stream: &mut TcpStream) -> Result<(u16, Vec<u8>), BridgeCallError> {
    let mut reader = BufReader::new(stream);
    let mut status_line = String::new();
    let n = reader.read_line(&mut status_line).map_err(|err| {
        BridgeCallError::Unavailable(format!("failed reading session bridge status line: {err}"))
    })?;
    if n == 0 {
        return Err(BridgeCallError::Unavailable(
            "session bridge closed connection without response".to_owned(),
        ));
    }

    let status: u16 = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|code| code.parse::<u16>().ok())
        .ok_or_else(|| {
            BridgeCallError::Unavailable(
                "malformed HTTP status line from session bridge".to_owned(),
            )
        })?;

    let mut content_length: Option<usize> = None;
    let mut is_chunked = false;
    loop {
        let mut line = String::new();
        let bytes = reader.read_line(&mut line).map_err(|err| {
            BridgeCallError::Unavailable(format!("failed reading session bridge headers: {err}"))
        })?;
        if bytes == 0 {
            break;
        }
        let trimmed = line.trim_end_matches(['\r', '\n']);
        if trimmed.is_empty() {
            break;
        }
        if let Some((name, value)) = trimmed.split_once(':') {
            let lower = name.trim().to_ascii_lowercase();
            let val = value.trim();
            if lower == "content-length" {
                if !val.is_empty() && val.bytes().all(|b| b.is_ascii_digit()) {
                    content_length = val.parse::<usize>().ok();
                } else {
                    return Err(BridgeCallError::Unavailable(
                        "invalid Content-Length from session bridge".to_owned(),
                    ));
                }
            } else if lower == "transfer-encoding" && val.to_ascii_lowercase().contains("chunked") {
                is_chunked = true;
            }
        }
    }

    let body = if is_chunked {
        read_chunked_sync(&mut reader)?
    } else if let Some(len) = content_length {
        if len > MAX_BRIDGE_RESPONSE_BYTES {
            return Err(BridgeCallError::Backend(McpBackendError::Internal(
                "session bridge response exceeds size limit".to_owned(),
            )));
        }
        let mut buf = vec![0u8; len];
        reader.read_exact(&mut buf).map_err(|err| {
            BridgeCallError::Unavailable(format!("truncated session bridge response body: {err}"))
        })?;
        buf
    } else {
        let mut buf = Vec::new();
        reader
            .by_ref()
            .take((MAX_BRIDGE_RESPONSE_BYTES + 1) as u64)
            .read_to_end(&mut buf)
            .map_err(|err| {
                BridgeCallError::Unavailable(format!("failed reading session bridge body: {err}"))
            })?;
        if buf.len() > MAX_BRIDGE_RESPONSE_BYTES {
            return Err(BridgeCallError::Backend(McpBackendError::Internal(
                "session bridge response exceeds size limit".to_owned(),
            )));
        }
        buf
    };

    Ok((status, body))
}

fn read_chunked_sync<R: BufRead>(reader: &mut R) -> Result<Vec<u8>, BridgeCallError> {
    let mut out = Vec::new();
    loop {
        let mut size_line = String::new();
        let n = reader.read_line(&mut size_line).map_err(|err| {
            BridgeCallError::Unavailable(format!("failed reading chunk size: {err}"))
        })?;
        if n == 0 {
            return Err(BridgeCallError::Unavailable(
                "unexpected EOF in chunked session bridge body".to_owned(),
            ));
        }
        let hex = size_line
            .trim_end_matches(['\r', '\n'])
            .split(';')
            .next()
            .unwrap_or("")
            .trim();
        if hex.is_empty() || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(BridgeCallError::Unavailable(
                "invalid chunk size in session bridge body".to_owned(),
            ));
        }
        let size = usize::from_str_radix(hex, 16).map_err(|_| {
            BridgeCallError::Unavailable("invalid chunk size in session bridge body".to_owned())
        })?;
        if size == 0 {
            break;
        }
        if out.len().saturating_add(size) > MAX_BRIDGE_RESPONSE_BYTES {
            return Err(BridgeCallError::Backend(McpBackendError::Internal(
                "chunked session bridge response exceeds size limit".to_owned(),
            )));
        }
        let start = out.len();
        out.resize(start + size, 0);
        reader.read_exact(&mut out[start..]).map_err(|err| {
            BridgeCallError::Unavailable(format!("truncated chunk payload: {err}"))
        })?;
        let mut crlf = [0u8; 2];
        reader
            .read_exact(&mut crlf)
            .map_err(|err| BridgeCallError::Unavailable(format!("missing chunk CRLF: {err}")))?;
    }
    Ok(out)
}
