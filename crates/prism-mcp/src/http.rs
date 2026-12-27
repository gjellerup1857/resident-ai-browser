//! Lightweight, hardened `127.0.0.1`-only Streamable HTTP/1.1 transport for `prism-mcp`.
//!
//! Security properties enforced on every incoming HTTP request:
//! 1. **Loopback-only binding**: Hard-coded `127.0.0.1` bind address (never `0.0.0.0`).
//! 2. **DNS Rebinding protection (`403 Forbidden`)**:
//!    - Strictly requires a single `Host` header equal to `127.0.0.1:<port>` or `localhost:<port>`.
//!    - If an `Origin` header is present, rejects any non-loopback or opaque (`null`) origin.
//! 3. **Constant-time Bearer Token auth (`401 Unauthorized`)**:
//!    - CSPRNG 256-bit token persisted to an isolated `0o600` file and verified on startup.
//!    - Every request must provide `Authorization: Bearer <token>`.
//! 4. **HTTP/1.1 framing hardening**:
//!    - Bounded header/body limits, connection timeout, smuggling rejection (forbids simultaneous
//!      `Content-Length` and `Transfer-Encoding`), and `Connection: close`.

use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use serde_json::json;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{watch, Semaphore};
use tokio::task::JoinHandle;
use url::Url;

use crate::error::TransportError;
use crate::protocol::McpServer;
use crate::token::{verify_token_file_permissions, BearerToken};

/// Maximum HTTP request header block size (16 KiB).
pub const MAX_HTTP_HEADER_BYTES: usize = 16 * 1024;
/// Maximum number of headers permitted per HTTP request.
pub const MAX_HTTP_HEADER_COUNT: usize = 64;
/// Maximum HTTP request body size (4 MiB).
pub const MAX_HTTP_BODY_BYTES: usize = 4 * 1024 * 1024;
/// Default per-connection I/O timeout.
const CONNECTION_IO_TIMEOUT: Duration = Duration::from_secs(10);
/// Maximum concurrent HTTP client connections.
const MAX_CONCURRENT_CONNECTIONS: usize = 64;

/// Configuration for the local `127.0.0.1` Streamable HTTP MCP server.
///
/// Notice that the bind IP is intentionally NOT configurable—only the TCP `port` can be chosen
/// (`0` selects an OS-assigned ephemeral port on `127.0.0.1`).
#[derive(Debug, Clone)]
pub struct HttpServerConfig {
    /// TCP port on `127.0.0.1` (`0` for ephemeral OS-assigned port).
    pub port: u16,
    /// Path where the CSPRNG bearer token will be written with strict `0o600` permissions.
    pub token_file_path: PathBuf,
    /// Whether to delete the ephemeral token file on graceful shutdown (default: `true`).
    pub remove_token_file_on_shutdown: bool,
}

impl HttpServerConfig {
    pub fn new(port: u16, token_file_path: impl Into<PathBuf>) -> Self {
        Self {
            port,
            token_file_path: token_file_path.into(),
            remove_token_file_on_shutdown: true,
        }
    }
}

/// Running handle for the local `127.0.0.1` MCP HTTP server.
pub struct HttpServerHandle {
    local_addr: SocketAddr,
    token: BearerToken,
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
    let shared_token = Arc::new(token.clone());
    let bound_port = local_addr.port();
    let conn_limit = Arc::new(Semaphore::new(MAX_CONCURRENT_CONNECTIONS));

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
                                let mut s = stream;
                                let _ = write_http_response(
                                    &mut s,
                                    503,
                                    "Service Unavailable",
                                    "application/json; charset=utf-8",
                                    &[],
                                    br#"{"error":"server busy"}"#,
                                ).await;
                                continue;
                            };

                            let srv = Arc::clone(&server);
                            let tok = Arc::clone(&shared_token);
                            tokio::spawn(async move {
                                let _permit = permit;
                                handle_connection(stream, srv, tok, bound_port).await;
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
        token,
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

struct ParsedHttpRequest {
    method: String,
    path: String,
    hosts: Vec<String>,
    origins: Vec<String>,
    authorizations: Vec<String>,
    accept: Option<String>,
    body: Vec<u8>,
}

enum ParseError {
    Empty,
    BadRequest(&'static str),
    PayloadTooLarge,
    NotImplemented(&'static str),
    Io(std::io::Error),
}

async fn handle_connection(
    stream: TcpStream,
    server: Arc<McpServer>,
    token: Arc<BearerToken>,
    bound_port: u16,
) {
    let mut reader = BufReader::new(stream);

    let parsed =
        match tokio::time::timeout(CONNECTION_IO_TIMEOUT, parse_http_request(&mut reader)).await {
            Ok(Ok(req)) => req,
            Ok(Err(ParseError::Empty)) => return,
            Ok(Err(ParseError::BadRequest(msg))) => {
                let mut stream = reader.into_inner();
                let body = serde_json::to_vec(&json!({ "error": msg })).unwrap_or_default();
                let _ = write_http_response(
                    &mut stream,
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
                let mut stream = reader.into_inner();
                let _ = write_http_response(
                    &mut stream,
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
                let mut stream = reader.into_inner();
                let body = serde_json::to_vec(&json!({ "error": msg })).unwrap_or_default();
                let _ = write_http_response(
                    &mut stream,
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
                tracing::debug!("local MCP HTTP connection read timed out");
                return;
            }
        };

    let mut stream = reader.into_inner();

    // 1. DNS Rebinding defense (Host + Origin) BEFORE authentication or routing.
    if !validate_host_header(&parsed.hosts, bound_port) || !validate_origin_header(&parsed.origins)
    {
        let _ = write_http_response(
            &mut stream,
            403,
            "Forbidden",
            "application/json; charset=utf-8",
            &[],
            br#"{"error":"forbidden host or origin (DNS rebinding protection)"}"#,
        )
        .await;
        return;
    }

    // 2. Constant-time Bearer Token authentication.
    let auth_ok = parsed.authorizations.len() == 1
        && token.verify_authorization_header(&parsed.authorizations[0]);
    if !auth_ok {
        let _ = write_http_response(
            &mut stream,
            401,
            "Unauthorized",
            "application/json; charset=utf-8",
            &[("WWW-Authenticate", "Bearer realm=\"prism-mcp\"")],
            br#"{"error":"missing or invalid bearer token"}"#,
        )
        .await;
        return;
    }

    // 3. Route validation (`/mcp` or `/`).
    let normalized_path = parsed.path.split('?').next().unwrap_or("");
    if normalized_path != "/mcp" && normalized_path != "/" {
        let _ = write_http_response(
            &mut stream,
            404,
            "Not Found",
            "application/json; charset=utf-8",
            &[],
            br#"{"error":"not found; use /mcp"}"#,
        )
        .await;
        return;
    }

    // 4. Method dispatch per MCP Streamable HTTP specification.
    match parsed.method.as_str() {
        "POST" => {
            let body_str = match std::str::from_utf8(&parsed.body) {
                Ok(s) => s,
                Err(_) => {
                    let _ = write_http_response(
                        &mut stream,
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

            match server.handle_json_str(body_str).await {
                None => {
                    // Valid JSON-RPC notification -> 202 Accepted with empty body.
                    let _ = write_http_response(
                        &mut stream,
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
                    if prefers_sse_only(parsed.accept.as_deref()) {
                        let mut sse_body = Vec::with_capacity(json_bytes.len() + 32);
                        sse_body.extend_from_slice(b"event: message\ndata: ");
                        sse_body.extend_from_slice(&json_bytes);
                        sse_body.extend_from_slice(b"\n\n");
                        let _ = write_http_response(
                            &mut stream,
                            200,
                            "OK",
                            "text/event-stream; charset=utf-8",
                            &[],
                            &sse_body,
                        )
                        .await;
                    } else {
                        let _ = write_http_response(
                            &mut stream,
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
                &mut stream,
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
                &mut stream,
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

fn prefers_sse_only(accept: Option<&str>) -> bool {
    let Some(header) = accept else {
        return false;
    };
    let lower = header.to_ascii_lowercase();
    lower.contains("text/event-stream")
        && !lower.contains("application/json")
        && !lower.contains("*/*")
}

async fn parse_http_request(
    reader: &mut BufReader<TcpStream>,
) -> Result<ParsedHttpRequest, ParseError> {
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

    let body = if let Some(te) = transfer_encoding {
        if te != "chunked" {
            return Err(ParseError::NotImplemented("unsupported Transfer-Encoding"));
        }
        read_chunked_body(reader).await?
    } else if let Some(len) = content_length {
        if len > MAX_HTTP_BODY_BYTES {
            return Err(ParseError::PayloadTooLarge);
        }
        let mut buf = vec![0u8; len];
        reader.read_exact(&mut buf).await.map_err(ParseError::Io)?;
        buf
    } else {
        Vec::new()
    };

    Ok(ParsedHttpRequest {
        method,
        path,
        hosts,
        origins,
        authorizations,
        accept,
        body,
    })
}

async fn read_header_line(
    reader: &mut BufReader<TcpStream>,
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

async fn read_chunked_body(reader: &mut BufReader<TcpStream>) -> Result<Vec<u8>, ParseError> {
    let mut body = Vec::new();
    let mut meta_bytes = 0usize;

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

        if body.len().saturating_add(chunk_size) > MAX_HTTP_BODY_BYTES {
            return Err(ParseError::PayloadTooLarge);
        }

        let start = body.len();
        body.resize(start + chunk_size, 0);
        reader
            .read_exact(&mut body[start..])
            .await
            .map_err(ParseError::Io)?;

        // Each chunk must be terminated by CRLF.
        let mut crlf = [0u8; 2];
        reader.read_exact(&mut crlf).await.map_err(ParseError::Io)?;
        if &crlf != b"\r\n" {
            return Err(ParseError::BadRequest("missing CRLF after chunk payload"));
        }
    }

    Ok(body)
}

async fn write_http_response(
    stream: &mut TcpStream,
    status_code: u16,
    reason: &str,
    content_type: &str,
    extra_headers: &[(&str, &str)],
    body: &[u8],
) -> std::io::Result<()> {
    let mut head = format!(
        "HTTP/1.1 {status_code} {reason}\r\n\
         Content-Type: {content_type}\r\n\
         Content-Length: {}\r\n\
         Cache-Control: no-store\r\n\
         X-Content-Type-Options: nosniff\r\n\
         Connection: close\r\n",
        body.len()
    );
    for (k, v) in extra_headers {
        head.push_str(k);
        head.push_str(": ");
        head.push_str(v);
        head.push_str("\r\n");
    }
    head.push_str("\r\n");

    stream.write_all(head.as_bytes()).await?;
    if !body.is_empty() {
        stream.write_all(body).await?;
    }
    stream.flush().await?;
    let _ = stream.shutdown().await;
    Ok(())
}
