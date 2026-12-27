//! Newline-delimited JSON-RPC 2.0 `stdio` transport for local MCP clients
//! (Cursor, Claude Desktop, Codex, Gemini CLI).

use std::sync::Arc;

use tokio::io::{self, AsyncBufRead, AsyncBufReadExt, AsyncWrite, AsyncWriteExt, BufReader};

use crate::error::jsonrpc_code;
use crate::protocol::{JsonRpcResponse, McpServer};

/// Maximum permitted byte length of a single stdio JSON-RPC line (4 MiB).
pub const MAX_STDIO_LINE_BYTES: usize = 4 * 1024 * 1024;

/// Runs the MCP `stdio` loop over arbitrary [`AsyncBufRead`] / [`AsyncWrite`] streams.
///
/// Using generic async I/O traits enables deterministic in-memory duplex testing without spawning
/// child processes.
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

    loop {
        buf.clear();
        let read_bytes = read_bounded_line(&mut reader, &mut buf, MAX_STDIO_LINE_BYTES).await?;
        if read_bytes == 0 {
            break; // Clean EOF
        }

        if read_bytes > MAX_STDIO_LINE_BYTES {
            let err_resp = JsonRpcResponse::error(
                serde_json::Value::Null,
                jsonrpc_code::INVALID_REQUEST,
                format!("Request exceeds maximum line length ({MAX_STDIO_LINE_BYTES} bytes)"),
                None,
            );
            write_json_line(&mut writer, &err_resp).await?;
            continue;
        }

        let line = match std::str::from_utf8(&buf) {
            Ok(s) => s.trim(),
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

        if let Some(response) = server.handle_json_str(line).await {
            write_json_line(&mut writer, &response).await?;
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

async fn write_json_line<W: AsyncWrite + Unpin>(
    writer: &mut W,
    response: &JsonRpcResponse,
) -> io::Result<()> {
    let mut encoded =
        serde_json::to_vec(response).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
    encoded.push(b'\n');
    writer.write_all(&encoded).await?;
    writer.flush().await
}

/// Reads bytes up to `\n` (or EOF), discarding excess bytes cleanly if a single line exceeds
/// `max_bytes` so a malformed giant frame cannot cause unbounded memory allocation.
async fn read_bounded_line<R: AsyncBufRead + Unpin>(
    reader: &mut R,
    out: &mut Vec<u8>,
    max_bytes: usize,
) -> io::Result<usize> {
    let mut total = 0usize;

    loop {
        let available = reader.fill_buf().await?;
        if available.is_empty() {
            return Ok(total);
        }

        if let Some(newline_pos) = available.iter().position(|&b| b == b'\n') {
            let chunk_len = newline_pos + 1;
            total = total.saturating_add(chunk_len);
            if total <= max_bytes {
                out.extend_from_slice(&available[..chunk_len]);
            } else {
                out.clear();
            }
            reader.consume(chunk_len);
            return Ok(total);
        }

        let chunk_len = available.len();
        total = total.saturating_add(chunk_len);
        if total <= max_bytes {
            out.extend_from_slice(available);
        } else {
            out.clear();
        }
        reader.consume(chunk_len);
    }
}
