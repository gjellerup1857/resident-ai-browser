//! Real Chrome DevTools Protocol (CDP) client over HTTP (`/json/list`)
//! and WebSocket (`Accessibility.getFullAXTree`, `DOMSnapshot.captureSnapshot`,
//! `Runtime.evaluate`, `Input.dispatchMouseEvent`, `Page.navigate`).

use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use thiserror::Error;
use tokio::net::TcpStream;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::{connect_async, MaybeTlsStream, WebSocketStream};

#[derive(Debug, Error)]
pub enum CdpError {
    #[error("HTTP request to Chrome DevTools endpoint failed: {0}")]
    Http(#[from] reqwest::Error),
    #[error("WebSocket transport error: {0}")]
    WebSocket(#[from] tokio_tungstenite::tungstenite::Error),
    #[error("JSON serialization/deserialization error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("CDP protocol error (code {code}): {message}")]
    Protocol { code: i64, message: String },
    #[error("CDP WebSocket closed before response for request id {0}")]
    ConnectionClosed(u64),
    #[error("CDP request timed out after {0:?}")]
    Timeout(Duration),
    #[error("No debuggable page target found at {0}")]
    NoPageTarget(String),
}

/// Target descriptor returned by Chrome `GET /json/list`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CdpTargetInfo {
    pub id: String,
    pub title: String,
    pub url: String,
    #[serde(rename = "type")]
    pub target_type: String,
    #[serde(rename = "webSocketDebuggerUrl")]
    pub web_socket_debugger_url: Option<String>,
}

/// Client for discovering Chrome DevTools targets over HTTP (`--remote-debugging-port=9222`).
#[derive(Debug, Clone)]
pub struct CdpDiscoveryClient {
    base_url: String,
    http: reqwest::Client,
}

impl CdpDiscoveryClient {
    /// Create a discovery client pointing at Chrome's remote debugging URL
    /// (e.g. `http://127.0.0.1:9222`).
    pub fn new(base_url: impl Into<String>) -> Result<Self, CdpError> {
        let http = reqwest::Client::builder()
            .no_proxy()
            .timeout(Duration::from_secs(5))
            .build()?;
        Ok(Self {
            base_url: base_url.into().trim_end_matches('/').to_string(),
            http,
        })
    }

    pub fn default_local() -> Result<Self, CdpError> {
        Self::new("http://127.0.0.1:9222")
    }

    /// Fetch `GET /json/list` from Chrome DevTools HTTP endpoint.
    pub async fn list_targets(&self) -> Result<Vec<CdpTargetInfo>, CdpError> {
        let url = format!("{}/json/list", self.base_url);
        let targets = self
            .http
            .get(&url)
            .send()
            .await?
            .error_for_status()?
            .json::<Vec<CdpTargetInfo>>()
            .await?;
        Ok(targets)
    }

    /// Connect directly to the first debuggable `page` target's WebSocket URL.
    pub async fn connect_first_page(&self) -> Result<(CdpTargetInfo, CdpSession), CdpError> {
        let targets = self.list_targets().await?;
        let target = targets
            .into_iter()
            .find(|t| t.target_type == "page" && t.web_socket_debugger_url.is_some())
            .ok_or_else(|| CdpError::NoPageTarget(self.base_url.clone()))?;
        let ws_url = target
            .web_socket_debugger_url
            .clone()
            .ok_or_else(|| CdpError::NoPageTarget(self.base_url.clone()))?;
        let session = CdpSession::connect(&ws_url).await?;
        Ok((target, session))
    }
}

#[derive(Debug, Serialize)]
struct CdpRequestPayload<'a> {
    id: u64,
    method: &'a str,
    params: Value,
}

#[derive(Debug, Deserialize)]
struct CdpWireMessage {
    id: Option<u64>,
    result: Option<Value>,
    error: Option<CdpProtocolErrorBody>,
}

#[derive(Debug, Deserialize)]
struct CdpProtocolErrorBody {
    code: i64,
    message: String,
}

/// Active WebSocket CDP session attached to a single page target.
pub struct CdpSession {
    ws: WebSocketStream<MaybeTlsStream<TcpStream>>,
    next_id: AtomicU64,
    request_timeout: Duration,
}

impl CdpSession {
    pub async fn connect(ws_url: &str) -> Result<Self, CdpError> {
        let (ws, _response) = connect_async(ws_url).await?;
        Ok(Self {
            ws,
            next_id: AtomicU64::new(1),
            request_timeout: Duration::from_secs(10),
        })
    }

    pub fn with_timeout(mut self, timeout: Duration) -> Self {
        self.request_timeout = timeout;
        self
    }

    /// Send an arbitrary CDP command and await its matching response by `id`.
    pub async fn send_command(&mut self, method: &str, params: Value) -> Result<Value, CdpError> {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let payload = CdpRequestPayload { id, method, params };
        let text = serde_json::to_string(&payload)?;
        self.ws.send(Message::Text(text.into())).await?;

        let timeout = self.request_timeout;
        let response = tokio::time::timeout(timeout, async {
            while let Some(frame) = self.ws.next().await {
                let msg = frame?;
                match msg {
                    Message::Text(raw) => {
                        let parsed: CdpWireMessage = serde_json::from_str(&raw)?;
                        if parsed.id == Some(id) {
                            if let Some(err) = parsed.error {
                                return Err(CdpError::Protocol {
                                    code: err.code,
                                    message: err.message,
                                });
                            }
                            return Ok(parsed.result.unwrap_or(Value::Null));
                        }
                        // Ignore asynchronous CDP event frames (no `id`) while awaiting response.
                    }
                    Message::Ping(bytes) => {
                        self.ws.send(Message::Pong(bytes)).await?;
                    }
                    Message::Close(_) => return Err(CdpError::ConnectionClosed(id)),
                    _ => {}
                }
            }
            Err(CdpError::ConnectionClosed(id))
        })
        .await
        .map_err(|_| CdpError::Timeout(timeout))??;

        Ok(response)
    }

    /// Call `Accessibility.getFullAXTree` to retrieve Chrome's full accessibility tree.
    pub async fn get_full_ax_tree(&mut self) -> Result<Value, CdpError> {
        self.send_command("Accessibility.getFullAXTree", json!({}))
            .await
    }

    /// Call `DOMSnapshot.captureSnapshot` to capture layout bounds and computed styles.
    pub async fn capture_dom_snapshot(&mut self) -> Result<Value, CdpError> {
        self.send_command(
            "DOMSnapshot.captureSnapshot",
            json!({
                "computedStyles": ["display", "visibility", "opacity"],
                "includeDOMRects": true,
                "includePaintOrder": false
            }),
        )
        .await
    }

    /// Call `Runtime.evaluate` with `returnByValue: true`.
    pub async fn evaluate_js(&mut self, expression: &str) -> Result<Value, CdpError> {
        self.send_command(
            "Runtime.evaluate",
            json!({
                "expression": expression,
                "returnByValue": true,
                "awaitPromise": true
            }),
        )
        .await
    }

    /// Dispatch a single `Input.dispatchMouseEvent` command.
    pub async fn dispatch_mouse_event(
        &mut self,
        event_type: &str,
        x: f64,
        y: f64,
        button: &str,
        click_count: u32,
    ) -> Result<Value, CdpError> {
        self.send_command(
            "Input.dispatchMouseEvent",
            json!({
                "type": event_type,
                "x": x,
                "y": y,
                "button": button,
                "clickCount": click_count
            }),
        )
        .await
    }

    /// Perform a complete left-click sequence (`mouseMoved` -> `mousePressed` -> `mouseReleased`).
    pub async fn click_at(&mut self, x: f64, y: f64) -> Result<(), CdpError> {
        self.dispatch_mouse_event("mouseMoved", x, y, "none", 0)
            .await?;
        self.dispatch_mouse_event("mousePressed", x, y, "left", 1)
            .await?;
        self.dispatch_mouse_event("mouseReleased", x, y, "left", 1)
            .await?;
        Ok(())
    }

    /// Call `Page.navigate` to navigate the target tab to `url`.
    pub async fn navigate(&mut self, url: &str) -> Result<Value, CdpError> {
        self.send_command("Page.navigate", json!({ "url": url }))
            .await
    }

    pub async fn close(mut self) -> Result<(), CdpError> {
        let _ = self.ws.close(None).await;
        Ok(())
    }
}
