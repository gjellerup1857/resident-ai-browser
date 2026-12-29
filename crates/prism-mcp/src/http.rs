//! Lightweight, hardened `127.0.0.1`-only Streamable HTTP/1.1 transport for `prism-mcp`.
//!
//! Security properties enforced on every incoming HTTP request:
//! 1. **Loopback-only binding**: Hard-coded `127.0.0.1` bind address (never `0.0.0.0`).
//! 2. **DNS Rebinding protection (`403 Forbidden`)**:
//!    - Strictly requires a single `Host` header equal to `127.0.0.1:<port>` or `localhost:<port>`.
//!    - If an `Origin` header is present, rejects any non-loopback or opaque (`null`) origin.
//! 3. **Constant-time Bearer Token auth (`401 Unauthorized`)**:
//!    - CSPRNG 256-bit token persisted to an isolated `0o600` file and verified on startup.
//!    - Every request (including `GET /mcp/events` SSE) must provide `Authorization: Bearer <token>`.
//! 4. **HTTP/1.1 framing hardening**:
//!    - Bounded header/body limits, connection timeout, smuggling rejection (forbids simultaneous
//!      `Content-Length` and `Transfer-Encoding`), and `Connection: close`.

use std::collections::{HashMap, VecDeque};
use std::fmt;
use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{broadcast, watch, Semaphore};
use tokio::task::JoinHandle;
use url::Url;

use crate::error::TransportError;
use crate::icon::{PRISM_FAVICON_ICO_BYTES, PRISM_ICON_DATA_URI, PRISM_ICON_PNG_BYTES};
use crate::oauth::{
    validate_host_header_with_remote, OAuthError, OAuthScope, RemoteOAuthManager,
    VerifiedRemoteSession,
};
use crate::protocol::{scope_remote_request, McpServer};
use crate::subscriptions::DomSubscriptionHub;
use crate::token::{verify_token_file_permissions, zeroize_string, BearerToken};

/// Default per-minute sliding-window HTTP rate limit (`0` disables rate limiting for load tests).
pub const DEFAULT_HTTP_RATE_LIMIT_PER_MINUTE: u32 = 120;
const RATE_LIMIT_WINDOW: Duration = Duration::from_secs(60);

/// Maximum HTTP request header block size (16 KiB).
pub const MAX_HTTP_HEADER_BYTES: usize = 16 * 1024;
/// Maximum number of headers permitted per HTTP request.
pub const MAX_HTTP_HEADER_COUNT: usize = 64;
/// Maximum HTTP request body size for authenticated `/mcp` requests (4 MiB).
pub const MAX_HTTP_BODY_BYTES: usize = 4 * 1024 * 1024;
/// Strict maximum HTTP request body size for unauthenticated public endpoints (e.g. OAuth
/// discovery/registration/token exchange and CORS preflight) (64 KiB).
pub const MAX_PUBLIC_HTTP_BODY_BYTES: usize = 64 * 1024;
/// Chunk size for incremental body reads (avoids pre-allocating declared `Content-Length`).
const BODY_READ_CHUNK_BYTES: usize = 16 * 1024;
/// Per-connection I/O timeout for reading the HTTP request line and headers.
const HEADER_READ_TIMEOUT: Duration = Duration::from_secs(10);
/// Per-connection I/O timeout for reading the HTTP request body after auth/routing checks pass.
const BODY_READ_TIMEOUT: Duration = Duration::from_secs(10);
/// Per-response write timeout (covers headers, body, flush, and half-close).
const RESPONSE_WRITE_TIMEOUT: Duration = Duration::from_secs(5);
/// Short write timeout for best-effort `503 Service Unavailable` overload responses.
const OVERLOAD_WRITE_TIMEOUT: Duration = Duration::from_secs(2);
/// Keep-alive SSE comment interval on `GET /mcp/events`.
const SSE_HEARTBEAT_INTERVAL: Duration = Duration::from_secs(15);
/// Maximum concurrent HTTP client connections.
const MAX_CONCURRENT_CONNECTIONS: usize = 64;
/// Maximum concurrent background tasks writing `503` overload responses to prevent task storms.
const MAX_CONCURRENT_OVERLOAD_RESPONSES: usize = 32;

/// Configuration for the local `127.0.0.1` Streamable HTTP MCP server.
///
/// Notice that the bind IP is intentionally NOT configurable—only the TCP `port` can be chosen
/// (`0` selects an OS-assigned ephemeral port on `127.0.0.1`).
#[derive(Clone)]
pub struct HttpServerConfig {
    /// TCP port on `127.0.0.1` (`0` for ephemeral OS-assigned port).
    pub port: u16,
    /// Path where the CSPRNG bearer token will be written with strict `0o600` permissions.
    pub token_file_path: PathBuf,
    /// Whether to delete the ephemeral token file on graceful shutdown (default: `true`).
    pub remove_token_file_on_shutdown: bool,
    /// Optional opt-in Remote MCP OAuth 2.1 + PKCE manager (default: `None`, disabled).
    pub remote_oauth: Option<Arc<RemoteOAuthManager>>,
    /// Per-minute sliding-window request rate limit across authenticated HTTP routes
    /// (default: `120`; `0` disables rate limiting for load testing).
    pub max_requests_per_minute: u32,
}

impl fmt::Debug for HttpServerConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("HttpServerConfig")
            .field("port", &self.port)
            .field("token_file_path", &self.token_file_path)
            .field(
                "remove_token_file_on_shutdown",
                &self.remove_token_file_on_shutdown,
            )
            .field("remote_oauth_enabled", &self.remote_oauth.is_some())
            .field("max_requests_per_minute", &self.max_requests_per_minute)
            .finish()
    }
}

impl HttpServerConfig {
    pub fn new(port: u16, token_file_path: impl Into<PathBuf>) -> Self {
        Self {
            port,
            token_file_path: token_file_path.into(),
            remove_token_file_on_shutdown: true,
            remote_oauth: None,
            max_requests_per_minute: DEFAULT_HTTP_RATE_LIMIT_PER_MINUTE,
        }
    }

    /// Sets the per-minute sliding-window rate limit (`0` disables rate limiting).
    pub fn with_max_requests_per_minute(mut self, max_requests_per_minute: u32) -> Self {
        self.max_requests_per_minute = max_requests_per_minute;
        self
    }
}

/// Sliding-window per-minute HTTP request rate limiter.
struct HttpRateLimiter {
    max_per_minute: u32,
    timestamps: Mutex<VecDeque<Instant>>,
}

impl HttpRateLimiter {
    fn new(max_per_minute: u32) -> Self {
        Self {
            max_per_minute,
            timestamps: Mutex::new(VecDeque::new()),
        }
    }

    /// Records a request if under quota; otherwise returns `Err(retry_after_secs)`.
    fn check_and_record(&self) -> Result<(), u64> {
        if self.max_per_minute == 0 {
            return Ok(());
        }
        let now = Instant::now();
        let mut guard = self.timestamps.lock().unwrap_or_else(|e| e.into_inner());
        while let Some(&front) = guard.front() {
            if now.saturating_duration_since(front) >= RATE_LIMIT_WINDOW {
                guard.pop_front();
            } else {
                break;
            }
        }
        if guard.len() >= self.max_per_minute as usize {
            let retry_after = guard
                .front()
                .map(|&oldest| {
                    let elapsed = now.saturating_duration_since(oldest);
                    RATE_LIMIT_WINDOW.saturating_sub(elapsed).as_secs().max(1)
                })
                .unwrap_or(60);
            return Err(retry_after);
        }
        guard.push_back(now);
        Ok(())
    }
}

/// Running handle for the local `127.0.0.1` MCP HTTP server.
pub struct HttpServerHandle {
    local_addr: SocketAddr,
    token: Arc<BearerToken>,
    token_file_path: PathBuf,
    remove_token_file_on_shutdown: bool,
    shutdown_tx: watch::Sender<bool>,
    task: JoinHandle<()>,
}

impl HttpServerHandle {
    /// Actual bound `127.0.0.1:<port>` address.
    pub fn local_addr(&self) -> SocketAddr {
        self.local_addr
    }

    /// Full Streamable HTTP endpoint URL (`http://127.0.0.1:<port>/mcp`).
    pub fn endpoint_url(&self) -> String {
        format!("http://127.0.0.1:{}/mcp", self.local_addr.port())
    }

    /// Full authenticated SSE events endpoint URL (`http://127.0.0.1:<port>/mcp/events`).
    pub fn events_endpoint_url(&self) -> String {
        format!("http://127.0.0.1:{}/mcp/events", self.local_addr.port())
    }

    /// Active CSPRNG bearer token for this server instance.
    pub fn token(&self) -> &BearerToken {
        &self.token
    }

    /// Filesystem path of the `0o600` isolated bearer token file.
    pub fn token_file_path(&self) -> &Path {
        &self.token_file_path
    }

    /// Gracefully stops accepting new connections and awaits server loop exit.
    pub async fn shutdown(self) {
        let _ = self.shutdown_tx.send(true);
        let _ = self.task.await;
        if self.remove_token_file_on_shutdown {
            let _ = std::fs::remove_file(&self.token_file_path);
        }
    }
}

/// Starts the local Streamable HTTP MCP server strictly bound to `127.0.0.1`.
///
/// Generates a fresh 256-bit CSPRNG bearer token, writes it to `config.token_file_path` with
/// `0o600` permissions, verifies the on-disk permissions, and only then begins accepting requests.
pub async fn start_http_server(
    server: Arc<McpServer>,
    config: HttpServerConfig,
) -> Result<HttpServerHandle, TransportError> {
    let token = BearerToken::generate();
    token.write_isolated_file(&config.token_file_path)?;
    // Defense-in-depth post-write permission check before exposing the socket.
    verify_token_file_permissions(&config.token_file_path)?;

    let bind_addr = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST, config.port));
    let listener = TcpListener::bind(bind_addr).await?;
    let local_addr = listener.local_addr()?;

    debug_assert_eq!(
        local_addr.ip(),
        std::net::IpAddr::V4(Ipv4Addr::LOCALHOST),
        "MCP HTTP server MUST only bind to 127.0.0.1"
    );

    let (shutdown_tx, mut shutdown_rx) = watch::channel(false);
    let shared_token = Arc::new(token);
    let handle_token = Arc::clone(&shared_token);
    let remote_oauth = config.remote_oauth.clone();
    let rate_limiter = Arc::new(HttpRateLimiter::new(config.max_requests_per_minute));
    let bound_port = local_addr.port();
    let conn_limit = Arc::new(Semaphore::new(MAX_CONCURRENT_CONNECTIONS));
    let overload_limit = Arc::new(Semaphore::new(MAX_CONCURRENT_OVERLOAD_RESPONSES));

    let task = tokio::spawn(async move {
        loop {
            tokio::select! {
                _ = shutdown_rx.changed() => {
                    if *shutdown_rx.borrow() {
                        break;
                    }
                }
                accept_res = listener.accept() => {
                    match accept_res {
                        Ok((stream, _peer)) => {
                            let Ok(permit) = Arc::clone(&conn_limit).try_acquire_owned() else {
                                // Never `.await` client I/O inside the accept loop; spawn a
                                // bounded, short-timeout task (or drop immediately under a storm).
                                if let Ok(overload_permit) =
                                    Arc::clone(&overload_limit).try_acquire_owned()
                                {
                                    tokio::spawn(async move {
                                        let _overload_permit = overload_permit;
                                        let mut s = stream;
                                        let _ = write_http_response_with_timeout(
                                            &mut s,
                                            503,
                                            "Service Unavailable",
                                            "application/json; charset=utf-8",
                                            &[],
                                            br#"{"error":"server busy"}"#,
                                            OVERLOAD_WRITE_TIMEOUT,
                                        )
                                        .await;
                                    });
                                } else {
                                    drop(stream);
                                }
                                continue;
                            };

                            let srv = Arc::clone(&server);
                            let tok = Arc::clone(&shared_token);
                            let remote_oauth_clone = remote_oauth.clone();
                            let rate_limiter_clone = Arc::clone(&rate_limiter);
                            let conn_shutdown = shutdown_rx.clone();
                            tokio::spawn(async move {
                                let _permit = permit;
                                handle_connection(
                                    stream,
                                    srv,
                                    tok,
                                    remote_oauth_clone,
                                    rate_limiter_clone,
                                    bound_port,
                                    conn_shutdown,
                                )
                                .await;
                            });
                        }
                        Err(err) => {
                            tracing::warn!(error = %err, "TCP accept error on local MCP HTTP listener");
                        }
                    }
                }
            }
        }
    });

    Ok(HttpServerHandle {
        local_addr,
        token: handle_token,
        token_file_path: config.token_file_path,
        remove_token_file_on_shutdown: config.remove_token_file_on_shutdown,
        shutdown_tx,
        task,
    })
}

/// Validates HTTP `Host` headers against DNS Rebinding attacks.
///
/// Requires exactly one `Host` header matching `127.0.0.1:<bound_port>` or
/// `localhost:<bound_port>` (case-insensitive hostname). Any foreign domain, subdomain trick
/// (e.g. `127.0.0.1.evil.com`), mismatched port, missing header, or duplicate header is rejected.
pub fn validate_host_header(hosts: &[String], bound_port: u16) -> bool {
    if hosts.len() != 1 {
        return false;
    }

    let host = hosts[0].trim().to_ascii_lowercase();
    let allowed_ip_port = format!("127.0.0.1:{bound_port}");
    let allowed_localhost_port = format!("localhost:{bound_port}");

    if host == allowed_ip_port || host == allowed_localhost_port {
        return true;
    }

    if bound_port == 80 && (host == "127.0.0.1" || host == "localhost") {
        return true;
    }

    false
}

/// Validates optional HTTP `Origin` headers against cross-origin / DNS Rebinding attacks.
///
/// - Absent `Origin` header is allowed (typical for local CLI/editor MCP clients).
/// - Duplicate `Origin` headers or `Origin: null` (sandboxed iframe) are rejected.
/// - Present `Origin` must be an `http` or `https` origin whose host is strictly `127.0.0.1`
///   or `localhost`, with no userinfo, path, query, or fragment.
pub fn validate_origin_header(origins: &[String]) -> bool {
    if origins.is_empty() {
        return true;
    }
    if origins.len() > 1 {
        return false;
    }

    let raw = origins[0].trim();
    if raw.is_empty() || raw.eq_ignore_ascii_case("null") {
        return false;
    }

    let Ok(parsed) = Url::parse(raw) else {
        return false;
    };

    if !matches!(parsed.scheme(), "http" | "https") {
        return false;
    }

    if !parsed.username().is_empty() || parsed.password().is_some() {
        return false;
    }

    if parsed.query().is_some() || parsed.fragment().is_some() {
        return false;
    }

    if parsed.path() != "/" && !parsed.path().is_empty() {
        return false;
    }

    matches!(parsed.host_str(), Some("127.0.0.1") | Some("localhost"))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum BodyFraming {
    None,
    ContentLength(usize),
    Chunked,
    UnsupportedTransferEncoding,
}

struct ParsedHttpHead {
    method: String,
    path: String,
    hosts: Vec<String>,
    origins: Vec<String>,
    authorizations: Vec<String>,
    accept: Option<String>,
    framing: BodyFraming,
}

impl Drop for ParsedHttpHead {
    fn drop(&mut self) {
        // CR-09: Scrub raw Bearer/OAuth authorization headers from heap memory before release.
        for auth in &mut self.authorizations {
            zeroize_string(auth);
        }
    }
}

impl ParsedHttpHead {
    fn declared_body_exceeds(&self, max_bytes: usize) -> bool {
        matches!(self.framing, BodyFraming::ContentLength(len) if len > max_bytes)
    }
}

#[derive(Debug)]
enum ParseError {
    Empty,
    BadRequest(&'static str),
    PayloadTooLarge,
    NotImplemented(&'static str),
    Io(std::io::Error),
}

fn is_trusted_remote_mcp_web_origin(host: &str, allowed_public_host: &str) -> bool {
    let h = host.trim().to_ascii_lowercase();
    if h == allowed_public_host.trim().to_ascii_lowercase() {
        return true;
    }
    matches!(
        h.as_str(),
        "gemini.google.com"
            | "aistudio.google.com"
            | "claude.ai"
            | "chatgpt.com"
            | "chat.openai.com"
    ) || h.ends_with(".google.com")
        || h.ends_with(".googleusercontent.com")
        || h.ends_with(".claude.ai")
        || h.ends_with(".anthropic.com")
        || h.ends_with(".openai.com")
        || h.ends_with(".chatgpt.com")
}

fn validate_origin_header_with_remote(
    origins: &[String],
    allowed_public_host: Option<&str>,
) -> bool {
    if validate_origin_header(origins) {
        return true;
    }
    let Some(public_host) = allowed_public_host else {
        return false;
    };
    if origins.len() != 1 {
        return false;
    }
    let Ok(parsed) = Url::parse(origins[0].trim()) else {
        return false;
    };
    if parsed.scheme() != "https"
        || !parsed.username().is_empty()
        || parsed.password().is_some()
        || parsed.query().is_some()
        || parsed.fragment().is_some()
        || (parsed.path() != "/" && !parsed.path().is_empty())
    {
        return false;
    }
    parsed
        .host_str()
        .map(|h| is_trusted_remote_mcp_web_origin(h, public_host))
        .unwrap_or(false)
}

fn html_escape(raw: &str) -> String {
    raw.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&#39;")
}

fn append_query_param(base_uri: &str, key: &str, value: &str) -> String {
    let sep = if base_uri.contains('?') { '&' } else { '?' };
    let mut encoded = String::with_capacity(value.len());
    for b in value.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            encoded.push(b as char);
        } else {
            encoded.push_str(&format!("%{b:02X}"));
        }
    }
    format!("{base_uri}{sep}{key}={encoded}")
}

fn render_oauth_consent_html(
    request_id: &str,
    client_name: &str,
    scopes: &[&str],
    public_host: &str,
    decision_action_path: &str,
) -> String {
    let esc_req = html_escape(request_id);
    let esc_client = html_escape(client_name);
    let esc_host = html_escape(public_host);
    let esc_action = html_escape(decision_action_path);
    let scopes_list = scopes
        .iter()
        .map(|s| format!("<li><code>{}</code></li>", html_escape(s)))
        .collect::<Vec<_>>()
        .join("");
    format!(
        r#"<!doctype html>
<html lang="zh-Hant">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1" />
  <title>Project Prism Remote MCP 授權確認</title>
  <link rel="icon" type="image/png" href="/icon.png" />
  <link rel="shortcut icon" href="/favicon.ico" />
  <style>
    body {{ font-family: -apple-system, BlinkMacSystemFont, sans-serif; background:#0f1115; color:#f3f4f6; display:flex; align-items:center; justify-content:center; min-height:100vh; margin:0; }}
    .card {{ background:#181b22; border:1px solid #2b303b; border-radius:14px; padding:28px; max-width:440px; width:92%; box-shadow:0 16px 40px rgba(0,0,0,.45); }}
    .brand {{ display:flex; align-items:center; gap:14px; margin-bottom:16px; }}
    .brand-icon {{ width:44px; height:44px; border-radius:10px; display:block; flex-shrink:0; box-shadow:0 4px 12px rgba(0,0,0,.35); }}
    .brand-label {{ font-size:12px; letter-spacing:.04em; text-transform:uppercase; color:#94a3b8; margin-bottom:2px; }}
    h1 {{ font-size:19px; margin:0; }}
    p {{ font-size:14px; line-height:1.55; color:#cbd5e1; margin:0 0 14px; }}
    ul {{ margin:0 0 18px; padding-left:20px; color:#e2e8f0; font-size:13px; }}
    code {{ background:#262b36; padding:2px 6px; border-radius:5px; }}
    .actions {{ display:flex; gap:10px; margin-top:18px; }}
    button {{ flex:1; padding:11px 14px; border-radius:9px; border:none; font-size:14px; font-weight:600; cursor:pointer; }}
    .approve {{ background:#3b82f6; color:#fff; }}
    .deny {{ background:#2b303b; color:#e2e8f0; }}
  </style>
</head>
<body>
  <div class="card">
    <div class="brand">
      <img class="brand-icon" src="{PRISM_ICON_DATA_URI}" alt="Project Prism" width="44" height="44" />
      <div>
        <div class="brand-label">Project Prism</div>
        <h1>授權遠端 MCP 連線</h1>
      </div>
    </div>
    <p><strong>{esc_client}</strong> 請求透過 <code>{esc_host}</code> 連線至你的本機 Project Prism 瀏覽器。</p>
    <p>請求權限範圍：</p>
    <ul>{scopes_list}</ul>
    <form method="POST" action="{esc_action}">
      <input type="hidden" name="request_id" value="{esc_req}" />
      <div class="actions">
        <button class="deny" type="submit" name="decision" value="deny">拒絕</button>
        <button class="approve" type="submit" name="decision" value="approve">核准連線</button>
      </div>
    </form>
  </div>
</body>
</html>"#
    )
}

fn percent_decode_component(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            b'%' if i + 2 < bytes.len() => {
                if let (Ok(hi), Ok(lo)) = (
                    std::str::from_utf8(&bytes[i + 1..i + 2])
                        .ok()
                        .and_then(|s| u8::from_str_radix(s, 16).ok())
                        .ok_or(()),
                    std::str::from_utf8(&bytes[i + 2..i + 3])
                        .ok()
                        .and_then(|s| u8::from_str_radix(s, 16).ok())
                        .ok_or(()),
                ) {
                    out.push((hi << 4) | lo);
                    i += 3;
                } else {
                    out.push(bytes[i]);
                    i += 1;
                }
            }
            b => {
                out.push(b);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn parse_query_params(query: &str) -> HashMap<String, String> {
    let mut map = HashMap::new();
    for pair in query.split('&') {
        if pair.is_empty() {
            continue;
        }
        let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
        map.insert(percent_decode_component(k), percent_decode_component(v));
    }
    map
}

fn parse_body_params(body: &[u8]) -> HashMap<String, String> {
    if let Ok(Value::Object(obj)) = serde_json::from_slice::<Value>(body) {
        let mut map = HashMap::new();
        for (k, v) in obj {
            if let Some(s) = v.as_str() {
                map.insert(k, s.to_owned());
            } else if let Some(b) = v.as_bool() {
                map.insert(k, b.to_string());
            }
        }
        return map;
    }
    if let Ok(text) = std::str::from_utf8(body) {
        return parse_query_params(text.trim());
    }
    HashMap::new()
}

fn oauth_error_response(err: &OAuthError) -> (u16, &'static str, &'static str, &'static str) {
    match err {
        OAuthError::InvalidRequest(msg) => (400, "Bad Request", "invalid_request", msg),
        OAuthError::InvalidClient(msg) => (401, "Unauthorized", "invalid_client", msg),
        OAuthError::InvalidGrant(msg) => (400, "Bad Request", "invalid_grant", msg),
        OAuthError::AccessDenied => (403, "Forbidden", "access_denied", "access denied"),
        OAuthError::RateLimited => (
            429,
            "Too Many Requests",
            "rate_limit_exceeded",
            "rate limit exceeded",
        ),
    }
}

fn log_remote_http_event(
    method: &str,
    path: &str,
    hosts: &[String],
    origins: &[String],
    has_auth: bool,
    status: u16,
    note: &str,
) {
    // CR-05: Structured tracing output only; never write to fixed `/tmp` paths.
    let host_s = hosts.first().map(String::as_str).unwrap_or("-");
    let origin_s = origins.first().map(String::as_str).unwrap_or("-");
    if status >= 400 {
        tracing::info!(
            target: "prism_mcp::remote_http",
            method,
            path,
            host = host_s,
            origin = origin_s,
            has_auth,
            status,
            note,
            "remote MCP HTTP event"
        );
    } else {
        tracing::debug!(
            target: "prism_mcp::remote_http",
            method,
            path,
            host = host_s,
            origin = origin_s,
            has_auth,
            status,
            note,
            "remote MCP HTTP event"
        );
    }
}

async fn read_http_body_or_respond(
    reader: &mut BufReader<TcpStream>,
    framing: BodyFraming,
    max_body_bytes: usize,
    extra_headers: &[(&str, &str)],
) -> Option<Vec<u8>> {
    match tokio::time::timeout(
        BODY_READ_TIMEOUT,
        read_http_body(reader, framing, max_body_bytes),
    )
    .await
    {
        Ok(Ok(body)) => Some(body),
        Ok(Err(ParseError::Empty)) => None,
        Ok(Err(ParseError::BadRequest(msg))) => {
            let body = serde_json::to_vec(&json!({ "error": msg })).unwrap_or_default();
            let _ = write_http_response(
                reader.get_mut(),
                400,
                "Bad Request",
                "application/json; charset=utf-8",
                extra_headers,
                &body,
            )
            .await;
            None
        }
        Ok(Err(ParseError::PayloadTooLarge)) => {
            let _ = write_http_response(
                reader.get_mut(),
                413,
                "Payload Too Large",
                "application/json; charset=utf-8",
                extra_headers,
                br#"{"error":"request body exceeds limit"}"#,
            )
            .await;
            None
        }
        Ok(Err(ParseError::NotImplemented(msg))) => {
            let body = serde_json::to_vec(&json!({ "error": msg })).unwrap_or_default();
            let _ = write_http_response(
                reader.get_mut(),
                501,
                "Not Implemented",
                "application/json; charset=utf-8",
                extra_headers,
                &body,
            )
            .await;
            None
        }
        Ok(Err(ParseError::Io(err))) => {
            tracing::debug!(error = %err, "local MCP HTTP body I/O error");
            None
        }
        Err(_) => {
            tracing::debug!("local MCP HTTP request body read timed out");
            None
        }
    }
}

async fn handle_connection(
    stream: TcpStream,
    server: Arc<McpServer>,
    token: Arc<BearerToken>,
    remote_oauth: Option<Arc<RemoteOAuthManager>>,
    rate_limiter: Arc<HttpRateLimiter>,
    bound_port: u16,
    shutdown_rx: watch::Receiver<bool>,
) {
    let mut reader = BufReader::new(stream);

    // Phase 1: Parse ONLY the request line and headers (zero body bytes read or allocated).
    let head = match tokio::time::timeout(HEADER_READ_TIMEOUT, parse_http_head(&mut reader)).await {
        Ok(Ok(req_head)) => req_head,
        Ok(Err(ParseError::Empty)) => return,
        Ok(Err(ParseError::BadRequest(msg))) => {
            let body = serde_json::to_vec(&json!({ "error": msg })).unwrap_or_default();
            let _ = write_http_response(
                reader.get_mut(),
                400,
                "Bad Request",
                "application/json; charset=utf-8",
                &[],
                &body,
            )
            .await;
            return;
        }
        Ok(Err(ParseError::PayloadTooLarge)) => {
            let _ = write_http_response(
                reader.get_mut(),
                413,
                "Payload Too Large",
                "application/json; charset=utf-8",
                &[],
                br#"{"error":"request body exceeds limit"}"#,
            )
            .await;
            return;
        }
        Ok(Err(ParseError::NotImplemented(msg))) => {
            let body = serde_json::to_vec(&json!({ "error": msg })).unwrap_or_default();
            let _ = write_http_response(
                reader.get_mut(),
                501,
                "Not Implemented",
                "application/json; charset=utf-8",
                &[],
                &body,
            )
            .await;
            return;
        }
        Ok(Err(ParseError::Io(err))) => {
            tracing::debug!(error = %err, "local MCP HTTP connection I/O error");
            return;
        }
        Err(_) => {
            tracing::debug!("local MCP HTTP header read timed out");
            return;
        }
    };

    // 1. DNS Rebinding defense (Host + Origin) BEFORE reading any body or running auth/routing.
    let allowed_public_host = remote_oauth
        .as_deref()
        .map(|m| m.config().allowed_public_host.as_str());
    let host_ok = if allowed_public_host.is_some() {
        validate_host_header_with_remote(&head.hosts, bound_port, allowed_public_host)
    } else {
        validate_host_header(&head.hosts, bound_port)
    };
    let origin_ok = validate_origin_header_with_remote(&head.origins, allowed_public_host);
    if !host_ok || !origin_ok {
        if remote_oauth.is_some() {
            log_remote_http_event(
                &head.method,
                &head.path,
                &head.hosts,
                &head.origins,
                !head.authorizations.is_empty(),
                403,
                if !host_ok {
                    "host_rejected"
                } else {
                    "origin_rejected"
                },
            );
        }
        let _ = write_http_response(
            reader.get_mut(),
            403,
            "Forbidden",
            "application/json; charset=utf-8",
            &[],
            br#"{"error":"forbidden host or origin (DNS rebinding protection)"}"#,
        )
        .await;
        return;
    }

    let (normalized_path, query_str) = match head.path.split_once('?') {
        Some((p, q)) => (p, q),
        None => (head.path.as_str(), ""),
    };

    let cors_origin = head.origins.first().map(|s| s.trim());

    // 1a. Public unauthenticated browser icon endpoints (also supports custom reverse tunnels).
    if matches!(head.method.as_str(), "GET" | "HEAD") {
        let icon_asset: Option<(&str, &[u8])> = match normalized_path {
            "/icon.png" | "/logo.png" | "/apple-touch-icon.png" => {
                Some(("image/png", PRISM_ICON_PNG_BYTES))
            }
            "/favicon.ico" => Some(("image/x-icon", PRISM_FAVICON_ICO_BYTES)),
            _ => None,
        };
        if let Some((content_type, bytes)) = icon_asset {
            let static_headers = [
                ("Cache-Control", "public, max-age=86400"),
                ("Access-Control-Allow-Origin", "*"),
            ];
            if head.declared_body_exceeds(MAX_PUBLIC_HTTP_BODY_BYTES) {
                let _ = write_http_response(
                    reader.get_mut(),
                    413,
                    "Payload Too Large",
                    "application/json; charset=utf-8",
                    &static_headers,
                    br#"{"error":"request body exceeds limit"}"#,
                )
                .await;
                return;
            }
            let _ = write_static_http_response(
                reader.get_mut(),
                200,
                "OK",
                content_type,
                &static_headers,
                bytes,
                head.method == "HEAD",
            )
            .await;
            return;
        }
    }

    // Handle CORS preflight cleanly when Remote Mode is active (strict 64 KiB body cap, 0 alloc).
    if head.method == "OPTIONS" && remote_oauth.is_some() {
        let mut headers: Vec<(&str, &str)> = vec![
            ("Access-Control-Allow-Methods", "GET, POST, DELETE, OPTIONS"),
            (
                "Access-Control-Allow-Headers",
                "Authorization, Content-Type, Accept, Mcp-Session-Id, MCP-Protocol-Version",
            ),
            (
                "Access-Control-Expose-Headers",
                "WWW-Authenticate, Mcp-Session-Id",
            ),
            ("Access-Control-Max-Age", "600"),
        ];
        if let Some(origin) = cors_origin {
            headers.push(("Access-Control-Allow-Origin", origin));
            headers.push(("Vary", "Origin"));
        } else {
            headers.push(("Access-Control-Allow-Origin", "*"));
        }
        if head.declared_body_exceeds(MAX_PUBLIC_HTTP_BODY_BYTES) {
            let _ = write_http_response(
                reader.get_mut(),
                413,
                "Payload Too Large",
                "application/json; charset=utf-8",
                &headers,
                br#"{"error":"request body exceeds limit"}"#,
            )
            .await;
            return;
        }
        log_remote_http_event(
            &head.method,
            normalized_path,
            &head.hosts,
            &head.origins,
            !head.authorizations.is_empty(),
            204,
            "cors_preflight",
        );
        let _ = write_http_response(
            reader.get_mut(),
            204,
            "No Content",
            "text/plain; charset=utf-8",
            &headers,
            b"",
        )
        .await;
        return;
    }

    // 1b. Opt-in Remote MCP OAuth 2.1 public discovery & lifecycle endpoints (strict 64 KiB cap).
    if let Some(mgr) = remote_oauth.as_deref() {
        let mut cors_headers: Vec<(&str, &str)> = Vec::new();
        if let Some(origin) = cors_origin {
            cors_headers.push(("Access-Control-Allow-Origin", origin));
            cors_headers.push(("Vary", "Origin"));
        } else {
            cors_headers.push(("Access-Control-Allow-Origin", "*"));
        }

        match (head.method.as_str(), normalized_path) {
            (
                "GET",
                "/.well-known/oauth-protected-resource"
                | "/.well-known/oauth-protected-resource/mcp",
            ) => {
                if head.declared_body_exceeds(MAX_PUBLIC_HTTP_BODY_BYTES) {
                    let _ = write_http_response(
                        reader.get_mut(),
                        413,
                        "Payload Too Large",
                        "application/json; charset=utf-8",
                        &cors_headers,
                        br#"{"error":"request body exceeds limit"}"#,
                    )
                    .await;
                    return;
                }
                log_remote_http_event(
                    &head.method,
                    normalized_path,
                    &head.hosts,
                    &head.origins,
                    false,
                    200,
                    "prm",
                );
                let body =
                    serde_json::to_vec(&mgr.protected_resource_metadata()).unwrap_or_default();
                let _ = write_http_response(
                    reader.get_mut(),
                    200,
                    "OK",
                    "application/json; charset=utf-8",
                    &cors_headers,
                    &body,
                )
                .await;
                return;
            }
            (
                "GET",
                "/.well-known/oauth-authorization-server"
                | "/.well-known/oauth-authorization-server/mcp"
                | "/.well-known/openid-configuration"
                | "/.well-known/openid-configuration/mcp",
            ) => {
                if head.declared_body_exceeds(MAX_PUBLIC_HTTP_BODY_BYTES) {
                    let _ = write_http_response(
                        reader.get_mut(),
                        413,
                        "Payload Too Large",
                        "application/json; charset=utf-8",
                        &cors_headers,
                        br#"{"error":"request body exceeds limit"}"#,
                    )
                    .await;
                    return;
                }
                log_remote_http_event(
                    &head.method,
                    normalized_path,
                    &head.hosts,
                    &head.origins,
                    false,
                    200,
                    "asm",
                );
                let body =
                    serde_json::to_vec(&mgr.authorization_server_metadata()).unwrap_or_default();
                let _ = write_http_response(
                    reader.get_mut(),
                    200,
                    "OK",
                    "application/json; charset=utf-8",
                    &cors_headers,
                    &body,
                )
                .await;
                return;
            }
            ("POST", "/oauth/register") => {
                let Some(req_body) = read_http_body_or_respond(
                    &mut reader,
                    head.framing,
                    MAX_PUBLIC_HTTP_BODY_BYTES,
                    &cors_headers,
                )
                .await
                else {
                    return;
                };
                let Ok(val) = serde_json::from_slice::<Value>(&req_body) else {
                    let _ = write_http_response(
                        reader.get_mut(),
                        400,
                        "Bad Request",
                        "application/json; charset=utf-8",
                        &cors_headers,
                        br#"{"error":"invalid_request"}"#,
                    )
                    .await;
                    return;
                };
                let client_name = val
                    .get("client_name")
                    .and_then(Value::as_str)
                    .unwrap_or("Remote MCP Client");
                let redirect_uris: Vec<String> = val
                    .get("redirect_uris")
                    .and_then(Value::as_array)
                    .map(|arr| {
                        arr.iter()
                            .filter_map(Value::as_str)
                            .map(str::to_owned)
                            .collect()
                    })
                    .unwrap_or_default();
                match mgr.register_client(client_name, redirect_uris) {
                    Ok(client) => {
                        let issued_at = std::time::SystemTime::now()
                            .duration_since(std::time::UNIX_EPOCH)
                            .map(|d| d.as_secs())
                            .unwrap_or(0);
                        log_remote_http_event(
                            &head.method,
                            normalized_path,
                            &head.hosts,
                            &head.origins,
                            false,
                            201,
                            "dcr_ok",
                        );
                        let body = serde_json::to_vec(&json!({
                            "client_id": client.client_id,
                            "client_id_issued_at": issued_at,
                            "client_name": client.client_name,
                            "redirect_uris": client.redirect_uris,
                            "token_endpoint_auth_method": "none",
                            "grant_types": ["authorization_code", "refresh_token"],
                            "response_types": ["code"]
                        }))
                        .unwrap_or_default();
                        let _ = write_http_response(
                            reader.get_mut(),
                            201,
                            "Created",
                            "application/json; charset=utf-8",
                            &cors_headers,
                            &body,
                        )
                        .await;
                    }
                    Err(err) => {
                        let (code, reason, err_code, desc) = oauth_error_response(&err);
                        let body = serde_json::to_vec(
                            &json!({ "error": err_code, "error_description": desc }),
                        )
                        .unwrap_or_default();
                        let _ = write_http_response(
                            reader.get_mut(),
                            code,
                            reason,
                            "application/json; charset=utf-8",
                            &cors_headers,
                            &body,
                        )
                        .await;
                    }
                }
                return;
            }
            ("GET", "/oauth/authorize") => {
                if head.declared_body_exceeds(MAX_PUBLIC_HTTP_BODY_BYTES) {
                    let _ = write_http_response(
                        reader.get_mut(),
                        413,
                        "Payload Too Large",
                        "application/json; charset=utf-8",
                        &cors_headers,
                        br#"{"error":"request body exceeds limit"}"#,
                    )
                    .await;
                    return;
                }
                let params = parse_query_params(query_str);
                let client_id = params.get("client_id").map(String::as_str).unwrap_or("");
                let redirect_uri = params.get("redirect_uri").map(String::as_str).unwrap_or("");
                let scope = params
                    .get("scope")
                    .map(String::as_str)
                    .unwrap_or("prism:read prism:act");
                let code_challenge = params
                    .get("code_challenge")
                    .map(String::as_str)
                    .unwrap_or("");
                let code_challenge_method = params
                    .get("code_challenge_method")
                    .map(String::as_str)
                    .unwrap_or("");
                let state_param = params.get("state").cloned();
                match mgr.create_pending_authorization(
                    client_id,
                    redirect_uri,
                    scope,
                    code_challenge,
                    code_challenge_method,
                    state_param,
                ) {
                    Ok(pending) => {
                        let scopes: Vec<&str> = pending
                            .requested_scopes
                            .iter()
                            .map(OAuthScope::as_str)
                            .collect();
                        let wants_json = head
                            .accept
                            .as_deref()
                            .map(|a| a.contains("application/json") && !a.contains("text/html"))
                            .unwrap_or(false);
                        if wants_json {
                            let body = serde_json::to_vec(&json!({
                                "request_id": pending.request_id,
                                "client_id": pending.client_id,
                                "client_name": pending.client_name,
                                "requested_scopes": scopes,
                                "status": "awaiting_native_consent"
                            }))
                            .unwrap_or_default();
                            let _ = write_http_response(
                                reader.get_mut(),
                                202,
                                "Accepted",
                                "application/json; charset=utf-8",
                                &cors_headers,
                                &body,
                            )
                            .await;
                        } else {
                            let html = render_oauth_consent_html(
                                &pending.request_id,
                                &pending.client_name,
                                &scopes,
                                &mgr.config().allowed_public_host,
                                &mgr.config().authorize_decision_path(),
                            );
                            let _ = write_http_response(
                                reader.get_mut(),
                                200,
                                "OK",
                                "text/html; charset=utf-8",
                                &[],
                                html.as_bytes(),
                            )
                            .await;
                        }
                    }
                    Err(err) => {
                        let (code, reason, err_code, desc) = oauth_error_response(&err);
                        let body = serde_json::to_vec(
                            &json!({ "error": err_code, "error_description": desc }),
                        )
                        .unwrap_or_default();
                        let _ = write_http_response(
                            reader.get_mut(),
                            code,
                            reason,
                            "application/json; charset=utf-8",
                            &cors_headers,
                            &body,
                        )
                        .await;
                    }
                }
                return;
            }
            ("POST", "/oauth/authorize/decision") => {
                let Some(req_body) = read_http_body_or_respond(
                    &mut reader,
                    head.framing,
                    MAX_PUBLIC_HTTP_BODY_BYTES,
                    &[],
                )
                .await
                else {
                    return;
                };
                let params = parse_body_params(&req_body);
                let request_id = params.get("request_id").map(String::as_str).unwrap_or("");
                let decision = params.get("decision").map(String::as_str).unwrap_or("deny");
                if decision == "approve" {
                    let approved_scopes = vec![
                        OAuthScope::PrismRead,
                        OAuthScope::PrismAct,
                        OAuthScope::PrismDebug,
                    ];
                    match mgr.approve_authorization(request_id, approved_scopes) {
                        Ok((code, redirect_uri, state_param)) => {
                            let mut loc = append_query_param(&redirect_uri, "code", &code);
                            loc = append_query_param(&loc, "iss", &mgr.config().issuer());
                            if let Some(st) = state_param {
                                loc = append_query_param(&loc, "state", &st);
                            }
                            log_remote_http_event(
                                &head.method,
                                normalized_path,
                                &head.hosts,
                                &head.origins,
                                false,
                                302,
                                "auth_approved",
                            );
                            let _ = write_http_response(
                                reader.get_mut(),
                                302,
                                "Found",
                                "text/plain; charset=utf-8",
                                &[("Location", loc.as_str())],
                                b"Redirecting...",
                            )
                            .await;
                        }
                        Err(err) => {
                            let (code, reason, err_code, desc) = oauth_error_response(&err);
                            let body = serde_json::to_vec(
                                &json!({ "error": err_code, "error_description": desc }),
                            )
                            .unwrap_or_default();
                            let _ = write_http_response(
                                reader.get_mut(),
                                code,
                                reason,
                                "application/json; charset=utf-8",
                                &[],
                                &body,
                            )
                            .await;
                        }
                    }
                } else {
                    match mgr.deny_authorization(request_id) {
                        Ok((redirect_uri, state_param)) => {
                            let mut loc =
                                append_query_param(&redirect_uri, "error", "access_denied");
                            if let Some(st) = state_param {
                                loc = append_query_param(&loc, "state", &st);
                            }
                            let _ = write_http_response(
                                reader.get_mut(),
                                302,
                                "Found",
                                "text/plain; charset=utf-8",
                                &[("Location", loc.as_str())],
                                b"Access denied",
                            )
                            .await;
                        }
                        Err(err) => {
                            let (code, reason, err_code, desc) = oauth_error_response(&err);
                            let body = serde_json::to_vec(
                                &json!({ "error": err_code, "error_description": desc }),
                            )
                            .unwrap_or_default();
                            let _ = write_http_response(
                                reader.get_mut(),
                                code,
                                reason,
                                "application/json; charset=utf-8",
                                &[],
                                &body,
                            )
                            .await;
                        }
                    }
                }
                return;
            }
            ("POST", "/oauth/token") => {
                let Some(req_body) = read_http_body_or_respond(
                    &mut reader,
                    head.framing,
                    MAX_PUBLIC_HTTP_BODY_BYTES,
                    &cors_headers,
                )
                .await
                else {
                    return;
                };
                let params = parse_body_params(&req_body);
                let grant_type = params.get("grant_type").map(String::as_str).unwrap_or("");
                let client_id = params.get("client_id").map(String::as_str).unwrap_or("");
                let res = match grant_type {
                    "authorization_code" => mgr.exchange_code_for_token(
                        client_id,
                        params.get("code").map(String::as_str).unwrap_or(""),
                        params.get("redirect_uri").map(String::as_str).unwrap_or(""),
                        params
                            .get("code_verifier")
                            .map(String::as_str)
                            .unwrap_or(""),
                    ),
                    "refresh_token" => mgr.refresh_access_token(
                        client_id,
                        params
                            .get("refresh_token")
                            .map(String::as_str)
                            .unwrap_or(""),
                    ),
                    _ => Err(OAuthError::InvalidRequest("unsupported grant_type")),
                };
                match res {
                    Ok(tok_resp) => {
                        let body = serde_json::to_vec(&tok_resp).unwrap_or_default();
                        let _ = write_http_response(
                            reader.get_mut(),
                            200,
                            "OK",
                            "application/json; charset=utf-8",
                            &cors_headers,
                            &body,
                        )
                        .await;
                    }
                    Err(err) => {
                        let (code, reason, err_code, desc) = oauth_error_response(&err);
                        let body = serde_json::to_vec(
                            &json!({ "error": err_code, "error_description": desc }),
                        )
                        .unwrap_or_default();
                        let _ = write_http_response(
                            reader.get_mut(),
                            code,
                            reason,
                            "application/json; charset=utf-8",
                            &cors_headers,
                            &body,
                        )
                        .await;
                    }
                }
                return;
            }
            ("POST", "/oauth/revoke") => {
                let Some(req_body) = read_http_body_or_respond(
                    &mut reader,
                    head.framing,
                    MAX_PUBLIC_HTTP_BODY_BYTES,
                    &cors_headers,
                )
                .await
                else {
                    return;
                };
                let params = parse_body_params(&req_body);
                if params.get("revoke_all").map(String::as_str) == Some("true") {
                    let is_local_admin = head.authorizations.len() == 1
                        && token.verify_authorization_header(&head.authorizations[0]);
                    if !is_local_admin {
                        let _ = write_http_response(
                            reader.get_mut(),
                            401,
                            "Unauthorized",
                            "application/json; charset=utf-8",
                            &[("WWW-Authenticate", "Bearer realm=\"prism-mcp\"")],
                            br#"{"error":"local bearer token required for revoke_all"}"#,
                        )
                        .await;
                        return;
                    }
                    let revoked_count = mgr.revoke_all();
                    let body = serde_json::to_vec(
                        &json!({ "revoked_all": true, "revoked_count": revoked_count }),
                    )
                    .unwrap_or_default();
                    let _ = write_http_response(
                        reader.get_mut(),
                        200,
                        "OK",
                        "application/json; charset=utf-8",
                        &cors_headers,
                        &body,
                    )
                    .await;
                    return;
                }
                let revoked = params
                    .get("token")
                    .map(|t| mgr.revoke_token(t))
                    .unwrap_or(false);
                let body = serde_json::to_vec(&json!({ "revoked": revoked })).unwrap_or_default();
                let _ = write_http_response(
                    reader.get_mut(),
                    200,
                    "OK",
                    "application/json; charset=utf-8",
                    &cors_headers,
                    &body,
                )
                .await;
                return;
            }
            _ => {}
        }
    }

    let www_auth_header = match remote_oauth.as_deref() {
        Some(mgr) => format!(
            "Bearer resource_metadata=\"{}\", scope=\"prism:read prism:act\"",
            mgr.config().protected_resource_metadata_url()
        ),
        None => "Bearer realm=\"prism-mcp\"".to_owned(),
    };

    // 2. Constant-time Bearer Token authentication (local 0600 token OR remote OAuth 2.1 token)
    // BEFORE reading or allocating any request body bytes.
    let mut remote_session: Option<VerifiedRemoteSession> = None;
    let local_auth_ok = head.authorizations.len() == 1
        && token.verify_authorization_header(&head.authorizations[0]);
    if !local_auth_ok {
        let mut unauth_headers: Vec<(&str, &str)> =
            vec![("WWW-Authenticate", www_auth_header.as_str())];
        if remote_oauth.is_some() {
            if let Some(origin) = cors_origin {
                unauth_headers.push(("Access-Control-Allow-Origin", origin));
                unauth_headers.push(("Vary", "Origin"));
            } else {
                unauth_headers.push(("Access-Control-Allow-Origin", "*"));
            }
            unauth_headers.push(("Access-Control-Expose-Headers", "WWW-Authenticate"));
        }
        if let (Some(mgr), true) = (remote_oauth.as_deref(), head.authorizations.len() == 1) {
            match mgr.verify_bearer_authorization(&head.authorizations[0]) {
                Ok(session) => remote_session = Some(session),
                Err(OAuthError::RateLimited) => {
                    log_remote_http_event(
                        &head.method,
                        normalized_path,
                        &head.hosts,
                        &head.origins,
                        true,
                        429,
                        "rate_limited",
                    );
                    let _ = write_http_response(
                        reader.get_mut(),
                        429,
                        "Too Many Requests",
                        "application/json; charset=utf-8",
                        &[("Retry-After", "60")],
                        br#"{"error":"rate_limit_exceeded"}"#,
                    )
                    .await;
                    return;
                }
                Err(_) => {
                    log_remote_http_event(
                        &head.method,
                        normalized_path,
                        &head.hosts,
                        &head.origins,
                        true,
                        401,
                        "invalid_bearer",
                    );
                    let _ = write_http_response(
                        reader.get_mut(),
                        401,
                        "Unauthorized",
                        "application/json; charset=utf-8",
                        &unauth_headers,
                        br#"{"error":"missing or invalid bearer token"}"#,
                    )
                    .await;
                    return;
                }
            }
        } else {
            if remote_oauth.is_some() {
                log_remote_http_event(
                    &head.method,
                    normalized_path,
                    &head.hosts,
                    &head.origins,
                    false,
                    401,
                    "challenge_sent",
                );
            }
            let _ = write_http_response(
                reader.get_mut(),
                401,
                "Unauthorized",
                "application/json; charset=utf-8",
                &unauth_headers,
                br#"{"error":"missing or invalid bearer token"}"#,
            )
            .await;
            return;
        }
    }

    // 2b. Per-minute sliding-window rate limit across all authenticated routes.
    if let Err(retry_after_secs) = rate_limiter.check_and_record() {
        let retry_after = retry_after_secs.to_string();
        let mut rl_headers: Vec<(&str, &str)> = vec![("Retry-After", retry_after.as_str())];
        if remote_oauth.is_some() {
            if let Some(origin) = cors_origin {
                rl_headers.push(("Access-Control-Allow-Origin", origin));
                rl_headers.push(("Vary", "Origin"));
            } else {
                rl_headers.push(("Access-Control-Allow-Origin", "*"));
            }
            log_remote_http_event(
                &head.method,
                normalized_path,
                &head.hosts,
                &head.origins,
                true,
                429,
                "http_rate_limited",
            );
        }
        let _ = write_http_response(
            reader.get_mut(),
            429,
            "Too Many Requests",
            "application/json; charset=utf-8",
            &rl_headers,
            br#"{"error":"rate_limit_exceeded"}"#,
        )
        .await;
        return;
    }

    // BLK-01: Treat ANY request authenticated with a remote OAuth 2.1 session as remote even when
    // a reverse tunnel (e.g. `cloudflared --http-host-header localhost:<port>`) rewrites `Host` to
    // loopback, as well as any request arriving via a non-loopback public tunnel Host.
    let is_remote_request = remote_session.is_some()
        || (remote_oauth.is_some() && !validate_host_header(&head.hosts, bound_port));

    // 3. Route validation (`/mcp`, `/`, or `/mcp/events` for authenticated SSE DOM pushes).
    if normalized_path == "/mcp/events" {
        if head.method == "GET" {
            let mut stream = reader.into_inner();
            serve_sse_events_stream(&mut stream, server.subscription_hub(), shutdown_rx).await;
        } else {
            let _ = write_http_response(
                reader.get_mut(),
                405,
                "Method Not Allowed",
                "application/json; charset=utf-8",
                &[("Allow", "GET")],
                br#"{"error":"method not allowed; use GET /mcp/events"}"#,
            )
            .await;
        }
        return;
    }

    if normalized_path != "/mcp" && normalized_path != "/" {
        let _ = write_http_response(
            reader.get_mut(),
            404,
            "Not Found",
            "application/json; charset=utf-8",
            &[],
            br#"{"error":"not found; use /mcp or /mcp/events"}"#,
        )
        .await;
        return;
    }

    // 4. Method dispatch per MCP Streamable HTTP specification.
    match head.method.as_str() {
        "POST" => {
            // Phase 2: Read request body ONLY after Host/Origin, Bearer auth, route, and method
            // checks all succeed, bounded by `MAX_HTTP_BODY_BYTES` and `BODY_READ_TIMEOUT`.
            let Some(req_body) =
                read_http_body_or_respond(&mut reader, head.framing, MAX_HTTP_BODY_BYTES, &[])
                    .await
            else {
                return;
            };

            let body_str = match std::str::from_utf8(&req_body) {
                Ok(s) => s,
                Err(_) => {
                    let _ = write_http_response(
                        reader.get_mut(),
                        400,
                        "Bad Request",
                        "application/json; charset=utf-8",
                        &[],
                        br#"{"error":"request body must be valid UTF-8"}"#,
                    )
                    .await;
                    return;
                }
            };

            let parsed_req = serde_json::from_str::<Value>(body_str).ok();

            if let Some(session) = remote_session.as_ref() {
                if let Some(ref req_val) = parsed_req {
                    if req_val.get("method").and_then(Value::as_str) == Some("tools/call") {
                        if let Some(tool_name) = req_val
                            .get("params")
                            .and_then(|p| p.get("name"))
                            .and_then(Value::as_str)
                        {
                            if !session.allows_tool(tool_name) {
                                let body = serde_json::to_vec(&json!({
                                    "error": "insufficient_scope",
                                    "tool": tool_name,
                                    "required_scope": OAuthScope::required_for_tool(tool_name).as_str()
                                }))
                                .unwrap_or_default();
                                let _ = write_http_response(
                                    reader.get_mut(),
                                    403,
                                    "Forbidden",
                                    "application/json; charset=utf-8",
                                    &[],
                                    &body,
                                )
                                .await;
                                return;
                            }
                        }
                    }
                }
            }

            // Remote/local Streamable HTTP SSE progress reporting for `prism_run_dsl` when client
            // requests `Accept: text/event-stream`.
            if accept_supports_sse(head.accept.as_deref()) {
                if let Some(progress_token) =
                    parsed_req.as_ref().and_then(extract_dsl_sse_progress_token)
                {
                    let mut sse_cors_headers: Vec<(&str, &str)> = Vec::new();
                    if remote_oauth.is_some() {
                        if let Some(origin) = cors_origin {
                            sse_cors_headers.push(("Access-Control-Allow-Origin", origin));
                            sse_cors_headers.push(("Vary", "Origin"));
                        } else {
                            sse_cors_headers.push(("Access-Control-Allow-Origin", "*"));
                        }
                    }
                    let mut stream = reader.into_inner();
                    serve_dsl_progress_sse(
                        &mut stream,
                        server,
                        body_str,
                        progress_token,
                        is_remote_request,
                        &sse_cors_headers,
                    )
                    .await;
                    return;
                }
            }

            match scope_remote_request(is_remote_request, server.handle_json_str(body_str)).await {
                None => {
                    // Valid JSON-RPC notification -> 202 Accepted with empty body.
                    let _ = write_http_response(
                        reader.get_mut(),
                        202,
                        "Accepted",
                        "application/json; charset=utf-8",
                        &[],
                        b"",
                    )
                    .await;
                }
                Some(resp) => {
                    let json_bytes = serde_json::to_vec(&resp).unwrap_or_else(|_| b"{}".to_vec());
                    if prefers_sse_only(head.accept.as_deref()) {
                        let mut sse_body = Vec::with_capacity(json_bytes.len() + 32);
                        sse_body.extend_from_slice(b"event: message\ndata: ");
                        sse_body.extend_from_slice(&json_bytes);
                        sse_body.extend_from_slice(b"\n\n");
                        let _ = write_http_response(
                            reader.get_mut(),
                            200,
                            "OK",
                            "text/event-stream; charset=utf-8",
                            &[],
                            &sse_body,
                        )
                        .await;
                    } else {
                        let _ = write_http_response(
                            reader.get_mut(),
                            200,
                            "OK",
                            "application/json; charset=utf-8",
                            &[],
                            &json_bytes,
                        )
                        .await;
                    }
                }
            }
        }
        "DELETE" => {
            let _ = write_http_response(
                reader.get_mut(),
                204,
                "No Content",
                "application/json; charset=utf-8",
                &[],
                b"",
            )
            .await;
        }
        _ => {
            let _ = write_http_response(
                reader.get_mut(),
                405,
                "Method Not Allowed",
                "application/json; charset=utf-8",
                &[("Allow", "POST, DELETE")],
                br#"{"error":"method not allowed"}"#,
            )
            .await;
        }
    }
}

async fn write_sse_chunk(stream: &mut TcpStream, data: &[u8]) -> std::io::Result<()> {
    tokio::time::timeout(RESPONSE_WRITE_TIMEOUT, async {
        stream.write_all(data).await?;
        stream.flush().await
    })
    .await
    .map_err(|_| {
        std::io::Error::new(std::io::ErrorKind::TimedOut, "SSE response write timed out")
    })?
}

async fn serve_sse_events_stream(
    stream: &mut TcpStream,
    hub: Arc<DomSubscriptionHub>,
    mut shutdown_rx: watch::Receiver<bool>,
) {
    let head = concat!(
        "HTTP/1.1 200 OK\r\n",
        "Content-Type: text/event-stream; charset=utf-8\r\n",
        "Cache-Control: no-store\r\n",
        "X-Content-Type-Options: nosniff\r\n",
        "Connection: close\r\n\r\n",
        ": connected\n\n"
    );

    if write_sse_chunk(stream, head.as_bytes()).await.is_err() {
        return;
    }

    let mut rx = hub.subscribe_receiver();
    let mut heartbeat = tokio::time::interval(SSE_HEARTBEAT_INTERVAL);
    heartbeat.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    // Consume the immediate first tick so heartbeats only fire after `SSE_HEARTBEAT_INTERVAL`.
    heartbeat.tick().await;

    loop {
        tokio::select! {
            res = shutdown_rx.changed() => {
                if res.is_err() || *shutdown_rx.borrow() {
                    break;
                }
            }
            _ = heartbeat.tick() => {
                if write_sse_chunk(stream, b": ping\n\n").await.is_err() {
                    break;
                }
            }
            event = rx.recv() => {
                match event {
                    Ok(dom_event) => {
                        let frame = DomSubscriptionHub::format_sse_frame(&dom_event);
                        if write_sse_chunk(stream, frame.as_bytes()).await.is_err() {
                            break;
                        }
                    }
                    Err(broadcast::error::RecvError::Lagged(skipped)) => {
                        let note = format!(": lagged {skipped}\n\n");
                        if write_sse_chunk(stream, note.as_bytes()).await.is_err() {
                            break;
                        }
                    }
                    Err(broadcast::error::RecvError::Closed) => break,
                }
            }
        }
    }

    let _ = tokio::time::timeout(OVERLOAD_WRITE_TIMEOUT, stream.shutdown()).await;
}

fn accept_supports_sse(accept: Option<&str>) -> bool {
    accept
        .map(|h| h.to_ascii_lowercase().contains("text/event-stream"))
        .unwrap_or(false)
}

fn extract_dsl_sse_progress_token(req_val: &Value) -> Option<Value> {
    let obj = req_val.as_object()?;
    let id = obj.get("id")?;
    if obj.get("method").and_then(Value::as_str) != Some("tools/call") {
        return None;
    }
    let params = obj.get("params")?.as_object()?;
    if params.get("name").and_then(Value::as_str) != Some("prism_run_dsl") {
        return None;
    }
    let token = params
        .get("_meta")
        .and_then(Value::as_object)
        .and_then(|meta| meta.get("progressToken"))
        .cloned()
        .unwrap_or_else(|| id.clone());
    Some(token)
}

fn format_sse_message_frame(payload: &Value) -> Vec<u8> {
    let json_bytes = serde_json::to_vec(payload).unwrap_or_else(|_| b"{}".to_vec());
    let mut frame = Vec::with_capacity(json_bytes.len() + 32);
    frame.extend_from_slice(b"event: message\ndata: ");
    frame.extend_from_slice(&json_bytes);
    frame.extend_from_slice(b"\n\n");
    frame
}

async fn serve_dsl_progress_sse(
    stream: &mut TcpStream,
    server: Arc<McpServer>,
    body_str: &str,
    progress_token: Value,
    is_remote_request: bool,
    extra_headers: &[(&str, &str)],
) {
    let mut head = String::from(
        "HTTP/1.1 200 OK\r\n\
         Content-Type: text/event-stream; charset=utf-8\r\n\
         Cache-Control: no-store\r\n\
         X-Content-Type-Options: nosniff\r\n\
         Connection: close\r\n",
    );
    for (k, v) in extra_headers {
        head.push_str(k);
        head.push_str(": ");
        head.push_str(v);
        head.push_str("\r\n");
    }
    head.push_str("\r\n");

    if write_sse_chunk(stream, head.as_bytes()).await.is_err() {
        return;
    }

    let start_notif = json!({
        "jsonrpc": "2.0",
        "method": "notifications/progress",
        "params": {
            "progressToken": progress_token,
            "progress": 0,
            "total": 100,
            "message": "Starting prism_run_dsl execution"
        }
    });
    if write_sse_chunk(stream, &format_sse_message_frame(&start_notif))
        .await
        .is_err()
    {
        return;
    }

    let response = scope_remote_request(is_remote_request, server.handle_json_str(body_str)).await;

    let completion_message = match response.as_ref() {
        Some(resp) if resp.error.is_some() => {
            "prism_run_dsl validation or dispatch failed".to_owned()
        }
        Some(resp) => {
            let is_err = resp
                .result
                .as_ref()
                .and_then(|r| r.get("isError"))
                .and_then(Value::as_bool)
                .unwrap_or(false);
            if is_err {
                "prism_run_dsl finished with tool error".to_owned()
            } else if let Some(steps) = resp
                .result
                .as_ref()
                .and_then(|r| r.get("structuredContent"))
                .and_then(|sc| sc.get("steps_executed"))
                .and_then(Value::as_u64)
            {
                format!("Completed prism_run_dsl execution ({steps} steps)")
            } else {
                "Completed prism_run_dsl execution".to_owned()
            }
        }
        None => "Completed prism_run_dsl execution".to_owned(),
    };

    let done_notif = json!({
        "jsonrpc": "2.0",
        "method": "notifications/progress",
        "params": {
            "progressToken": progress_token,
            "progress": 100,
            "total": 100,
            "message": completion_message
        }
    });
    if write_sse_chunk(stream, &format_sse_message_frame(&done_notif))
        .await
        .is_err()
    {
        return;
    }

    if let Some(resp) = response {
        let resp_val = serde_json::to_value(&resp).unwrap_or_else(|_| json!({}));
        let _ = write_sse_chunk(stream, &format_sse_message_frame(&resp_val)).await;
    }

    let _ = tokio::time::timeout(OVERLOAD_WRITE_TIMEOUT, stream.shutdown()).await;
}

fn prefers_sse_only(accept: Option<&str>) -> bool {
    let Some(header) = accept else {
        return false;
    };
    let lower = header.to_ascii_lowercase();
    lower.contains("text/event-stream")
        && !lower.contains("application/json")
        && !lower.contains("*/*")
}

/// Phase 1 parser: reads ONLY the HTTP request line and headers (strictly bounded by
/// `MAX_HTTP_HEADER_BYTES` and `MAX_HTTP_HEADER_COUNT`) without reading or allocating any body.
async fn parse_http_head<R: AsyncRead + Unpin>(
    reader: &mut BufReader<R>,
) -> Result<ParsedHttpHead, ParseError> {
    let mut header_bytes_read = 0usize;
    let mut request_line = String::new();
    let n = read_header_line(reader, &mut request_line, &mut header_bytes_read).await?;
    if n == 0 {
        return Err(ParseError::Empty);
    }

    let trimmed_req_line = request_line.trim_end_matches(['\r', '\n']);
    let mut parts = trimmed_req_line.split(' ');
    let method = parts
        .next()
        .filter(|s| !s.is_empty())
        .ok_or(ParseError::BadRequest("malformed HTTP request line"))?
        .to_owned();
    let path = parts
        .next()
        .filter(|s| !s.is_empty())
        .ok_or(ParseError::BadRequest("malformed HTTP request target"))?
        .to_owned();
    let version = parts
        .next()
        .ok_or(ParseError::BadRequest("missing HTTP version"))?;
    if parts.next().is_some() || !matches!(version, "HTTP/1.1" | "HTTP/1.0") {
        return Err(ParseError::BadRequest("unsupported HTTP version"));
    }

    let mut hosts = Vec::new();
    let mut origins = Vec::new();
    let mut authorizations = Vec::new();
    let mut accept = None;
    let mut content_length: Option<usize> = None;
    let mut transfer_encoding: Option<String> = None;
    let mut header_count = 0usize;

    loop {
        let mut line = String::new();
        let bytes = read_header_line(reader, &mut line, &mut header_bytes_read).await?;
        if bytes == 0 {
            return Err(ParseError::BadRequest("unexpected EOF in HTTP headers"));
        }

        let trimmed = line.trim_end_matches(['\r', '\n']);
        if trimmed.is_empty() {
            break;
        }

        header_count += 1;
        if header_count > MAX_HTTP_HEADER_COUNT {
            return Err(ParseError::BadRequest("too many HTTP headers"));
        }

        let Some((raw_name, raw_value)) = trimmed.split_once(':') else {
            return Err(ParseError::BadRequest("malformed HTTP header"));
        };
        if raw_name.is_empty() || raw_name.bytes().any(|b| b.is_ascii_whitespace()) {
            return Err(ParseError::BadRequest("invalid HTTP header name"));
        }

        let name = raw_name.to_ascii_lowercase();
        let value = raw_value.trim().to_owned();

        match name.as_str() {
            "host" => hosts.push(value),
            "origin" => origins.push(value),
            "authorization" => authorizations.push(value),
            "accept" => accept = Some(value),
            "content-length" => {
                // CR-09: Reject leading `+` / non-digit signs before parsing `Content-Length`.
                if value.is_empty() || !value.bytes().all(|b| b.is_ascii_digit()) {
                    return Err(ParseError::BadRequest("invalid Content-Length header"));
                }
                let parsed_len = value
                    .parse::<usize>()
                    .map_err(|_| ParseError::BadRequest("invalid Content-Length header"))?;
                if let Some(prev) = content_length {
                    if prev != parsed_len {
                        return Err(ParseError::BadRequest("conflicting Content-Length headers"));
                    }
                } else {
                    content_length = Some(parsed_len);
                }
            }
            "transfer-encoding" => {
                if transfer_encoding.is_some() {
                    return Err(ParseError::BadRequest("duplicate Transfer-Encoding header"));
                }
                transfer_encoding = Some(value.to_ascii_lowercase());
            }
            _ => {}
        }
    }

    // Reject conflicting framing headers to prevent HTTP Request Smuggling.
    if content_length.is_some() && transfer_encoding.is_some() {
        return Err(ParseError::BadRequest(
            "both Content-Length and Transfer-Encoding present",
        ));
    }

    let framing = if let Some(te) = transfer_encoding {
        if te == "chunked" {
            BodyFraming::Chunked
        } else {
            BodyFraming::UnsupportedTransferEncoding
        }
    } else if let Some(len) = content_length {
        BodyFraming::ContentLength(len)
    } else {
        BodyFraming::None
    };

    Ok(ParsedHttpHead {
        method,
        path,
        hosts,
        origins,
        authorizations,
        accept,
        framing,
    })
}

/// Phase 2 body reader: enforces `max_body_bytes` before allocating and reads incrementally in
/// bounded chunks so a client declaring a huge `Content-Length` without sending payload cannot
/// trigger upfront memory allocation.
async fn read_http_body<R: AsyncRead + Unpin>(
    reader: &mut BufReader<R>,
    framing: BodyFraming,
    max_body_bytes: usize,
) -> Result<Vec<u8>, ParseError> {
    match framing {
        BodyFraming::None => Ok(Vec::new()),
        BodyFraming::UnsupportedTransferEncoding => {
            Err(ParseError::NotImplemented("unsupported Transfer-Encoding"))
        }
        BodyFraming::ContentLength(len) => {
            if len > max_body_bytes {
                return Err(ParseError::PayloadTooLarge);
            }
            if len == 0 {
                return Ok(Vec::new());
            }
            let mut body = Vec::with_capacity(len.min(BODY_READ_CHUNK_BYTES));
            let mut remaining = len;
            let mut scratch = [0u8; BODY_READ_CHUNK_BYTES];
            while remaining > 0 {
                let to_read = remaining.min(scratch.len());
                let n = reader
                    .read(&mut scratch[..to_read])
                    .await
                    .map_err(ParseError::Io)?;
                if n == 0 {
                    return Err(ParseError::Io(std::io::Error::new(
                        std::io::ErrorKind::UnexpectedEof,
                        "unexpected EOF while reading HTTP request body",
                    )));
                }
                body.extend_from_slice(&scratch[..n]);
                remaining -= n;
            }
            Ok(body)
        }
        BodyFraming::Chunked => read_chunked_body(reader, max_body_bytes).await,
    }
}

async fn read_header_line<R: AsyncRead + Unpin>(
    reader: &mut BufReader<R>,
    out: &mut String,
    total_read: &mut usize,
) -> Result<usize, ParseError> {
    let mut raw = Vec::new();
    let remaining = MAX_HTTP_HEADER_BYTES.saturating_sub(*total_read);
    if remaining == 0 {
        return Err(ParseError::BadRequest("HTTP headers exceed maximum size"));
    }

    loop {
        let available = reader.fill_buf().await.map_err(ParseError::Io)?;
        if available.is_empty() {
            if raw.is_empty() {
                return Ok(0);
            }
            return Err(ParseError::BadRequest("unterminated HTTP header line"));
        }

        if let Some(pos) = available.iter().position(|&b| b == b'\n') {
            let take = pos + 1;
            if raw.len() + take > remaining {
                return Err(ParseError::BadRequest("HTTP headers exceed maximum size"));
            }
            raw.extend_from_slice(&available[..take]);
            reader.consume(take);
            break;
        } else {
            let take = available.len();
            if raw.len() + take > remaining {
                return Err(ParseError::BadRequest("HTTP headers exceed maximum size"));
            }
            raw.extend_from_slice(available);
            reader.consume(take);
        }
    }

    let len = raw.len();
    *total_read += len;
    let s = String::from_utf8(raw).map_err(|_| ParseError::BadRequest("non-UTF8 HTTP header"))?;
    out.push_str(&s);
    Ok(len)
}

async fn read_chunked_body<R: AsyncRead + Unpin>(
    reader: &mut BufReader<R>,
    max_body_bytes: usize,
) -> Result<Vec<u8>, ParseError> {
    let mut body = Vec::new();
    let mut meta_bytes = 0usize;
    let mut scratch = [0u8; BODY_READ_CHUNK_BYTES];

    loop {
        let mut size_line = String::new();
        let n = read_header_line(reader, &mut size_line, &mut meta_bytes).await?;
        if n == 0 {
            return Err(ParseError::BadRequest("unexpected EOF in chunked body"));
        }

        let size_hex = size_line
            .trim_end_matches(['\r', '\n'])
            .split(';')
            .next()
            .unwrap_or("")
            .trim();
        // CR-09: Reject leading `+` or non-hex characters in chunk size.
        if size_hex.is_empty() || !size_hex.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(ParseError::BadRequest("invalid chunk size"));
        }
        let chunk_size = usize::from_str_radix(size_hex, 16)
            .map_err(|_| ParseError::BadRequest("invalid chunk size"))?;

        if chunk_size == 0 {
            // Drain trailer lines until empty CRLF.
            loop {
                let mut trailer = String::new();
                let tn = read_header_line(reader, &mut trailer, &mut meta_bytes).await?;
                if tn == 0 || trailer.trim_end_matches(['\r', '\n']).is_empty() {
                    break;
                }
            }
            break;
        }

        if body.len().saturating_add(chunk_size) > max_body_bytes {
            return Err(ParseError::PayloadTooLarge);
        }

        let mut remaining = chunk_size;
        while remaining > 0 {
            let to_read = remaining.min(scratch.len());
            let read_n = reader
                .read(&mut scratch[..to_read])
                .await
                .map_err(ParseError::Io)?;
            if read_n == 0 {
                return Err(ParseError::Io(std::io::Error::new(
                    std::io::ErrorKind::UnexpectedEof,
                    "unexpected EOF in chunked payload",
                )));
            }
            body.extend_from_slice(&scratch[..read_n]);
            remaining -= read_n;
        }

        // Each chunk must be terminated by CRLF.
        let mut crlf = [0u8; 2];
        reader.read_exact(&mut crlf).await.map_err(ParseError::Io)?;
        if &crlf != b"\r\n" {
            return Err(ParseError::BadRequest("missing CRLF after chunk payload"));
        }
    }

    Ok(body)
}

async fn write_static_http_response(
    stream: &mut TcpStream,
    status_code: u16,
    reason: &str,
    content_type: &str,
    extra_headers: &[(&str, &str)],
    body: &[u8],
    head_only: bool,
) -> std::io::Result<()> {
    write_http_response_inner(
        stream,
        status_code,
        reason,
        content_type,
        extra_headers,
        body,
        head_only,
        RESPONSE_WRITE_TIMEOUT,
    )
    .await
}

async fn write_http_response(
    stream: &mut TcpStream,
    status_code: u16,
    reason: &str,
    content_type: &str,
    extra_headers: &[(&str, &str)],
    body: &[u8],
) -> std::io::Result<()> {
    write_http_response_with_timeout(
        stream,
        status_code,
        reason,
        content_type,
        extra_headers,
        body,
        RESPONSE_WRITE_TIMEOUT,
    )
    .await
}

async fn write_http_response_with_timeout<W: AsyncWrite + Unpin>(
    stream: &mut W,
    status_code: u16,
    reason: &str,
    content_type: &str,
    extra_headers: &[(&str, &str)],
    body: &[u8],
    timeout_duration: Duration,
) -> std::io::Result<()> {
    write_http_response_inner(
        stream,
        status_code,
        reason,
        content_type,
        extra_headers,
        body,
        false,
        timeout_duration,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn write_http_response_inner<W: AsyncWrite + Unpin>(
    stream: &mut W,
    status_code: u16,
    reason: &str,
    content_type: &str,
    extra_headers: &[(&str, &str)],
    body: &[u8],
    head_only: bool,
    timeout_duration: Duration,
) -> std::io::Result<()> {
    let has_custom_cache_control = extra_headers
        .iter()
        .any(|(k, _)| k.eq_ignore_ascii_case("cache-control"));
    let mut head = format!(
        "HTTP/1.1 {status_code} {reason}\r\n\
         Content-Type: {content_type}\r\n\
         Content-Length: {}\r\n\
         X-Content-Type-Options: nosniff\r\n\
         Connection: close\r\n",
        body.len()
    );
    if !has_custom_cache_control {
        head.push_str("Cache-Control: no-store\r\n");
    }
    for (k, v) in extra_headers {
        head.push_str(k);
        head.push_str(": ");
        head.push_str(v);
        head.push_str("\r\n");
    }
    head.push_str("\r\n");

    tokio::time::timeout(timeout_duration, async {
        stream.write_all(head.as_bytes()).await?;
        if !head_only && !body.is_empty() {
            stream.write_all(body).await?;
        }
        stream.flush().await?;
        let _ = stream.shutdown().await;
        Ok(())
    })
    .await
    .map_err(|_| {
        std::io::Error::new(
            std::io::ErrorKind::TimedOut,
            "HTTP response write timed out",
        )
    })?
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::pin::Pin;
    use std::task::{Context, Poll};
    use std::time::Instant;

    struct StalledWriter;

    impl AsyncWrite for StalledWriter {
        fn poll_write(
            self: Pin<&mut Self>,
            _cx: &mut Context<'_>,
            _buf: &[u8],
        ) -> Poll<std::io::Result<usize>> {
            Poll::Pending
        }

        fn poll_flush(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
            Poll::Pending
        }

        fn poll_shutdown(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
            Poll::Pending
        }
    }

    #[tokio::test]
    async fn write_http_response_times_out_on_stalled_writer() {
        let mut writer = StalledWriter;
        let started = Instant::now();
        let err = write_http_response_with_timeout(
            &mut writer,
            200,
            "OK",
            "application/json; charset=utf-8",
            &[],
            br#"{"ok":true}"#,
            Duration::from_millis(50),
        )
        .await
        .expect_err("stalled writer must time out");

        assert_eq!(err.kind(), std::io::ErrorKind::TimedOut);
        assert!(
            started.elapsed() < Duration::from_secs(1),
            "write timeout took too long: {:?}",
            started.elapsed()
        );
    }

    #[tokio::test]
    async fn write_http_response_times_out_on_backpressured_duplex() {
        let (mut writer, _unread_peer) = tokio::io::duplex(64);
        let large_body = vec![b'x'; 4096];
        let started = Instant::now();
        let err = write_http_response_with_timeout(
            &mut writer,
            200,
            "OK",
            "application/octet-stream",
            &[],
            &large_body,
            Duration::from_millis(50),
        )
        .await
        .expect_err("backpressured unread duplex must time out");

        assert_eq!(err.kind(), std::io::ErrorKind::TimedOut);
        assert!(started.elapsed() < Duration::from_secs(1));
    }

    #[tokio::test]
    async fn parse_http_head_returns_without_waiting_for_declared_large_body() {
        let (mut client, server_side) = tokio::io::duplex(1024);
        client
            .write_all(
                b"POST /mcp HTTP/1.1\r\n\
                  Host: 127.0.0.1:8787\r\n\
                  Content-Length: 4194304\r\n\
                  \r\n",
            )
            .await
            .unwrap();
        client.flush().await.unwrap();
        // Deliberately keep `client` open without sending any body bytes.

        let mut reader = BufReader::new(server_side);
        let head = tokio::time::timeout(Duration::from_millis(200), parse_http_head(&mut reader))
            .await
            .expect("header parse must not wait for body")
            .expect("valid HTTP head");

        assert_eq!(head.method, "POST");
        assert_eq!(head.path, "/mcp");
        assert_eq!(head.framing, BodyFraming::ContentLength(4_194_304));

        // Enforcing the 64 KiB public cap must reject immediately without reading body.
        let err = tokio::time::timeout(
            Duration::from_millis(200),
            read_http_body(&mut reader, head.framing, MAX_PUBLIC_HTTP_BODY_BYTES),
        )
        .await
        .expect("payload limit check must not wait for body")
        .expect_err("must reject 4 MiB against 64 KiB cap");
        assert!(matches!(err, ParseError::PayloadTooLarge));
    }

    #[tokio::test]
    async fn cr09_rejects_plus_signed_content_length_and_chunk_size_and_zeroizes_auth_on_drop() {
        // 1. Reject leading `+` in Content-Length.
        let (mut client, server_side) = tokio::io::duplex(1024);
        client
            .write_all(
                b"POST /mcp HTTP/1.1\r\n\
                  Host: 127.0.0.1:8787\r\n\
                  Content-Length: +5\r\n\
                  \r\nhello",
            )
            .await
            .unwrap();
        drop(client);
        let mut reader = BufReader::new(server_side);
        let Err(err) = parse_http_head(&mut reader).await else {
            panic!("Content-Length: +5 must be rejected");
        };
        assert!(matches!(
            err,
            ParseError::BadRequest("invalid Content-Length header")
        ));

        // 2. Reject leading `+` in chunked Transfer-Encoding size.
        let (mut client, server_side) = tokio::io::duplex(1024);
        client.write_all(b"+5\r\nhello\r\n0\r\n\r\n").await.unwrap();
        drop(client);
        let mut reader = BufReader::new(server_side);
        let err = read_chunked_body(&mut reader, MAX_HTTP_BODY_BYTES)
            .await
            .expect_err("chunk size '+5' must be rejected");
        assert!(matches!(err, ParseError::BadRequest("invalid chunk size")));

        // 3. ParsedHttpHead::drop zeroizes stored Authorization strings in-place.
        let mut head = ParsedHttpHead {
            method: "POST".to_owned(),
            path: "/mcp".to_owned(),
            hosts: vec!["127.0.0.1:8787".to_owned()],
            origins: vec![],
            authorizations: vec!["Bearer secret_bearer_token_cr09_value".to_owned()],
            accept: None,
            framing: BodyFraming::None,
        };
        let cap = head.authorizations[0].capacity();
        assert!(cap >= "Bearer secret_bearer_token_cr09_value".len());
        zeroize_string(&mut head.authorizations[0]);
        assert!(head.authorizations[0].is_empty());
        let buf = unsafe { std::slice::from_raw_parts(head.authorizations[0].as_ptr(), cap) };
        assert!(
            buf.iter().all(|&b| b == 0),
            "authorization buffer must be completely zeroized"
        );
        drop(head);
    }

    #[test]
    fn http_rate_limiter_enforces_quota_and_supports_zero_unlimited() {
        let limited = HttpRateLimiter::new(2);
        assert!(limited.check_and_record().is_ok());
        assert!(limited.check_and_record().is_ok());
        let retry_after = limited
            .check_and_record()
            .expect_err("3rd request must be rate limited");
        assert!((1..=60).contains(&retry_after));

        let unlimited = HttpRateLimiter::new(0);
        for _ in 0..200 {
            assert!(unlimited.check_and_record().is_ok());
        }
    }
}
