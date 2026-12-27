//! Offline Chrome DevTools Protocol replay server.
//!
//! Serves real HTTP `GET /json/list` AND real RFC 6455 WebSocket CDP sessions on
//! `127.0.0.1:<ephemeral_port>` so the full CDP client + `PrismEngine` pipeline
//! can be tested deterministically without a live Chrome binary.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};

use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::task::JoinHandle;
use tokio_tungstenite::tungstenite::Message;

use crate::cdp_client::CdpTargetInfo;

/// Recorded CDP command received by the replay server.
#[derive(Debug, Clone, PartialEq)]
pub struct RecordedCdpCommand {
    pub target_id: String,
    pub method: String,
    pub params: Value,
}

/// Fixture data for one replayed Chrome target.
#[derive(Debug, Clone)]
pub struct ReplayTargetFixture {
    pub id: String,
    pub title: String,
    pub url: String,
    pub html: String,
    pub full_ax_tree: Value,
    pub dom_snapshot: Value,
}

struct ReplayState {
    targets: HashMap<String, ReplayTargetFixture>,
    recorded: Vec<RecordedCdpCommand>,
}

/// In-process real HTTP + WebSocket CDP replay server bound to `127.0.0.1:0`.
pub struct OfflineCdpReplayServer {
    addr: SocketAddr,
    state: Arc<Mutex<ReplayState>>,
    handle: JoinHandle<()>,
}

impl OfflineCdpReplayServer {
    pub async fn start(fixtures: Vec<ReplayTargetFixture>) -> std::io::Result<Self> {
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let addr = listener.local_addr()?;

        let mut targets = HashMap::new();
        for f in fixtures {
            targets.insert(f.id.clone(), f);
        }

        let state = Arc::new(Mutex::new(ReplayState {
            targets,
            recorded: Vec::new(),
        }));
        let state_clone = Arc::clone(&state);

        let handle = tokio::spawn(async move {
            loop {
                let Ok((stream, _peer)) = listener.accept().await else {
                    break;
                };
                let st = Arc::clone(&state_clone);
                tokio::spawn(async move {
                    let _ = handle_connection(stream, addr, st).await;
                });
            }
        });

        Ok(Self {
            addr,
            state,
            handle,
        })
    }

    pub fn http_base_url(&self) -> String {
        format!("http://{}", self.addr)
    }

    pub fn ws_url_for_target(&self, target_id: &str) -> String {
        format!("ws://{}/devtools/page/{}", self.addr, target_id)
    }

    pub fn recorded_commands(&self) -> Vec<RecordedCdpCommand> {
        self.state
            .lock()
            .map(|s| s.recorded.clone())
            .unwrap_or_default()
    }
}

impl Drop for OfflineCdpReplayServer {
    fn drop(&mut self) {
        self.handle.abort();
    }
}

async fn handle_connection(
    mut stream: TcpStream,
    addr: SocketAddr,
    state: Arc<Mutex<ReplayState>>,
) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let mut peek_buf = [0u8; 512];
    let n = stream.peek(&mut peek_buf).await?;
    if n == 0 {
        return Ok(());
    }
    let head = String::from_utf8_lossy(&peek_buf[..n]);
    let request_line = head.lines().next().unwrap_or_default();
    let path = request_line.split_whitespace().nth(1).unwrap_or("/");

    if path == "/json/list" || path == "/json" {
        let mut drain = vec![0u8; 4096];
        let _ = stream.read(&mut drain).await?;

        let list: Vec<CdpTargetInfo> = {
            let guard = state.lock().unwrap();
            let mut items: Vec<CdpTargetInfo> = guard
                .targets
                .values()
                .map(|t| CdpTargetInfo {
                    id: t.id.clone(),
                    title: t.title.clone(),
                    url: t.url.clone(),
                    target_type: "page".to_string(),
                    web_socket_debugger_url: Some(format!("ws://{}/devtools/page/{}", addr, t.id)),
                })
                .collect();
            items.sort_by(|a, b| a.id.cmp(&b.id));
            items
        };

        let body = serde_json::to_string(&list)?;
        let resp = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            body.len(),
            body
        );
        stream.write_all(resp.as_bytes()).await?;
        stream.flush().await?;
        return Ok(());
    }

    if let Some(target_id) = path.strip_prefix("/devtools/page/") {
        let target_id = target_id.to_string();
        let mut ws = tokio_tungstenite::accept_async(stream).await?;

        while let Some(frame) = ws.next().await {
            let msg = frame?;
            if let Message::Text(raw) = msg {
                let req: Value = serde_json::from_str(&raw)?;
                let id = req.get("id").and_then(Value::as_u64).unwrap_or(0);
                let method = req
                    .get("method")
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .to_string();
                let params = req.get("params").cloned().unwrap_or(json!({}));

                let response_payload = {
                    let mut guard = state.lock().unwrap();
                    guard.recorded.push(RecordedCdpCommand {
                        target_id: target_id.clone(),
                        method: method.clone(),
                        params: params.clone(),
                    });

                    match method.as_str() {
                        "Accessibility.getFullAXTree" => {
                            if let Some(t) = guard.targets.get(&target_id) {
                                json!({ "id": id, "result": t.full_ax_tree })
                            } else {
                                json!({ "id": id, "error": { "code": -32000, "message": "Target not found" } })
                            }
                        }
                        "DOMSnapshot.captureSnapshot" => {
                            if let Some(t) = guard.targets.get(&target_id) {
                                json!({ "id": id, "result": t.dom_snapshot })
                            } else {
                                json!({ "id": id, "error": { "code": -32000, "message": "Target not found" } })
                            }
                        }
                        "Runtime.evaluate" => {
                            let expr = params
                                .get("expression")
                                .and_then(Value::as_str)
                                .unwrap_or_default();
                            let value = match guard.targets.get(&target_id) {
                                Some(t) if expr.contains("outerHTML") => {
                                    Value::String(t.html.clone())
                                }
                                Some(t) if expr.contains("document.title") => {
                                    Value::String(t.title.clone())
                                }
                                Some(t) if expr.contains("location.href") => {
                                    Value::String(t.url.clone())
                                }
                                _ => json!("ok"),
                            };
                            json!({
                                "id": id,
                                "result": {
                                    "result": {
                                        "type": "string",
                                        "value": value
                                    }
                                }
                            })
                        }
                        "Input.dispatchMouseEvent" => {
                            json!({ "id": id, "result": {} })
                        }
                        "Page.navigate" => {
                            if let Some(new_url) = params.get("url").and_then(Value::as_str) {
                                if let Some(t) = guard.targets.get_mut(&target_id) {
                                    t.url = new_url.to_string();
                                }
                            }
                            json!({ "id": id, "result": { "frameId": "frame-1" } })
                        }
                        _ => json!({ "id": id, "result": {} }),
                    }
                };

                ws.send(Message::Text(response_payload.to_string().into()))
                    .await?;
            }
        }
        return Ok(());
    }

    let not_found = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    stream.write_all(not_found.as_bytes()).await?;
    Ok(())
}
