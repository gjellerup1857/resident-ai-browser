//! Newline-delimited JSON-RPC 2.0 `stdio` transport for local MCP clients
//! (Cursor, Claude Desktop, Codex, Gemini CLI), with cancel-safe asynchronous push support
//! for `notifications/prism/dom_changed` events from [`crate::DomSubscriptionHub`].

use std::sync::Arc;

use serde::Serialize;
use tokio::io::{self, AsyncBufRead, AsyncBufReadExt, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::sync::broadcast;

use crate::error::jsonrpc_code;
use crate::protocol::{JsonRpcResponse, McpServer};
use crate::subscriptions::DomSubscriptionHub;

/// Maximum permitted byte length of a single stdio JSON-RPC line (4 MiB).
pub const MAX_STDIO_LINE_BYTES: usize = 4 * 1024 * 1024;

/// Runs the MCP `stdio` loop over arbitrary [`AsyncBufRead`] / [`AsyncWrite`] streams.
///
/// Using generic async I/O traits enables deterministic in-memory duplex testing without spawning
/// child processes. Concurrently forwards DOM change notifications emitted on
/// `server.subscription_hub()` without corrupting partially buffered incoming lines.
pub async fn serve_stdio<R, W>(
    server: Arc<McpServer>,
    mut reader: R,
    mut writer: W,
) -> io::Result<()>
where
    R: AsyncBufRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let mut buf = Vec::with_capacity(4096);
    let mut total_bytes = 0usize;
    let hub = server.subscription_hub();
    let mut dom_rx = hub.subscribe_receiver();
    let mut dom_channel_open = true;

    loop {
        let step_result = if dom_channel_open {
            tokio::select! {
                res = read_bounded_line_step(&mut reader, &mut buf, &mut total_bytes, MAX_STDIO_LINE_BYTES) => {
                    Some(res?)
                }
                event = dom_rx.recv() => {
                    match event {
                        Ok(dom_event) => {
                            let notification = DomSubscriptionHub::format_jsonrpc_notification(&dom_event);
                            write_json_line(&mut writer, &notification).await?;
                        }
                        Err(broadcast::error::RecvError::Lagged(skipped)) => {
                            tracing::debug!(skipped, "stdio DOM notification stream lagged");
                        }
                        Err(broadcast::error::RecvError::Closed) => {
                            dom_channel_open = false;
                        }
                    }
                    None
                }
            }
        } else {
            Some(
                read_bounded_line_step(
                    &mut reader,
                    &mut buf,
                    &mut total_bytes,
                    MAX_STDIO_LINE_BYTES,
                )
                .await?,
            )
        };

        let Some(step) = step_result else {
            continue;
        };

        match step {
            LineStep::NeedMore => continue,
            LineStep::Eof => {
                while let Ok(dom_event) = dom_rx.try_recv() {
                    let notification = DomSubscriptionHub::format_jsonrpc_notification(&dom_event);
                    write_json_line(&mut writer, &notification).await?;
                }
                break;
            }
            LineStep::Complete => {
                let read_bytes = total_bytes;
                total_bytes = 0;

                if read_bytes > MAX_STDIO_LINE_BYTES {
                    buf.clear();
                    let err_resp = JsonRpcResponse::error(
                        serde_json::Value::Null,
                        jsonrpc_code::INVALID_REQUEST,
                        format!(
                            "Request exceeds maximum line length ({MAX_STDIO_LINE_BYTES} bytes)"
                        ),
                        None,
                    );
                    write_json_line(&mut writer, &err_resp).await?;
                    continue;
                }

                let line_res = std::str::from_utf8(&buf).map(|s| s.trim().to_owned());
                buf.clear();

                let line = match line_res {
                    Ok(s) => s,
                    Err(err) => {
                        let err_resp = JsonRpcResponse::error(
                            serde_json::Value::Null,
                            jsonrpc_code::PARSE_ERROR,
                            format!("Invalid UTF-8 frame: {err}"),
                            None,
                        );
                        write_json_line(&mut writer, &err_resp).await?;
                        continue;
                    }
                };

                if line.is_empty() {
                    continue;
                }

                if let Some(response) = server.handle_json_str(&line).await {
                    write_json_line(&mut writer, &response).await?;
                }
            }
        }
    }

    writer.flush().await
}

/// Runs the MCP `stdio` loop bound to real process `stdin` and `stdout`.
pub async fn serve_process_stdio(server: Arc<McpServer>) -> io::Result<()> {
    let reader = BufReader::new(io::stdin());
    let writer = io::stdout();
    serve_stdio(server, reader, writer).await
}

async fn write_json_line<W: AsyncWrite + Unpin, T: Serialize>(
    writer: &mut W,
    message: &T,
) -> io::Result<()> {
    let mut encoded =
        serde_json::to_vec(message).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
    encoded.push(b'\n');
    writer.write_all(&encoded).await?;
    writer.flush().await
}

enum LineStep {
    NeedMore,
    Complete,
    Eof,
}

/// Cancel-safe single step of bounded newline reading: suspends only inside `reader.fill_buf()`,
/// preserving all already-buffered bytes in `out` if a concurrent DOM notification fires inside
/// `tokio::select!`.
async fn read_bounded_line_step<R: AsyncBufRead + Unpin>(
    reader: &mut R,
    out: &mut Vec<u8>,
    total: &mut usize,
    max_bytes: usize,
) -> io::Result<LineStep> {
    let available = reader.fill_buf().await?;
    if available.is_empty() {
        return if *total > 0 {
            Ok(LineStep::Complete)
        } else {
            Ok(LineStep::Eof)
        };
    }

    if let Some(newline_pos) = available.iter().position(|&b| b == b'\n') {
        let chunk_len = newline_pos + 1;
        *total = total.saturating_add(chunk_len);
        if *total <= max_bytes {
            out.extend_from_slice(&available[..chunk_len]);
        } else {
            out.clear();
        }
        reader.consume(chunk_len);
        return Ok(LineStep::Complete);
    }

    let chunk_len = available.len();
    *total = total.saturating_add(chunk_len);
    if *total <= max_bytes {
        out.extend_from_slice(available);
    } else {
        out.clear();
    }
    reader.consume(chunk_len);
    Ok(LineStep::NeedMore)
}
