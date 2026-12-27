//! MCP JSON-RPC 2.0 protocol dispatcher.
//!
//! Handles `initialize`, `notifications/initialized`, `ping`, `tools/list`, and `tools/call`.

use std::sync::Arc;

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::error::{jsonrpc_code, McpBackendError};
use crate::schema::{tool_definitions, validate_tool_call, ValidatedToolCall};
use crate::types::PrismBackend;

/// Supported MCP protocol versions (newest first).
pub const SUPPORTED_PROTOCOL_VERSIONS: [&str; 2] = ["2025-03-26", "2024-11-05"];
/// Default MCP protocol version advertised during `initialize`.
pub const DEFAULT_PROTOCOL_VERSION: &str = "2025-03-26";

/// Raw JSON-RPC 2.0 error object.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct JsonRpcError {
    pub code: i32,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub data: Option<Value>,
}

/// Raw JSON-RPC 2.0 response envelope.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct JsonRpcResponse {
    pub jsonrpc: String,
    pub id: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<JsonRpcError>,
}

impl JsonRpcResponse {
    pub fn success(id: Value, result: Value) -> Self {
        Self {
            jsonrpc: "2.0".to_owned(),
            id,
            result: Some(result),
            error: None,
        }
    }

    pub fn error(id: Value, code: i32, message: impl Into<String>, data: Option<Value>) -> Self {
        Self {
            jsonrpc: "2.0".to_owned(),
            id,
            result: None,
            error: Some(JsonRpcError {
                code,
                message: message.into(),
                data,
            }),
        }
    }
}

/// Core stateless MCP JSON-RPC 2.0 server backed by an implementation of [`PrismBackend`].
#[derive(Clone)]
pub struct McpServer {
    backend: Arc<dyn PrismBackend>,
    server_name: String,
    server_version: String,
}

impl std::fmt::Debug for McpServer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("McpServer")
            .field("server_name", &self.server_name)
            .field("server_version", &self.server_version)
            .finish()
    }
}

impl McpServer {
    /// Creates a new [`McpServer`] wrapping the given [`PrismBackend`].
    pub fn new(backend: Arc<dyn PrismBackend>) -> Self {
        Self {
            backend,
            server_name: "prism-mcp".to_owned(),
            server_version: env!("CARGO_PKG_VERSION").to_owned(),
        }
    }

    /// Parses and dispatches a single raw JSON-RPC 2.0 UTF-8 payload.
    ///
    /// Returns `None` for valid JSON-RPC notifications (requests with no `id` field), and
    /// `Some(JsonRpcResponse)` for all requests and protocol/parse errors.
    pub async fn handle_json_str(&self, raw: &str) -> Option<JsonRpcResponse> {
        let value: Value = match serde_json::from_str(raw) {
            Ok(v) => v,
            Err(err) => {
                return Some(JsonRpcResponse::error(
                    Value::Null,
                    jsonrpc_code::PARSE_ERROR,
                    format!("Parse error: {err}"),
                    None,
                ));
            }
        };
        self.handle_value(value).await
    }

    /// Dispatches a parsed JSON value representing a single JSON-RPC 2.0 message.
    pub async fn handle_value(&self, value: Value) -> Option<JsonRpcResponse> {
        let obj = match value.as_object() {
            Some(map) => map,
            None => {
                return Some(JsonRpcResponse::error(
                    Value::Null,
                    jsonrpc_code::INVALID_REQUEST,
                    "Invalid Request: expected JSON object",
                    None,
                ));
            }
        };

        let id = obj.get("id").cloned();

        // Validate JSON-RPC version.
        if obj.get("jsonrpc").and_then(Value::as_str) != Some("2.0") {
            return Some(JsonRpcResponse::error(
                id.unwrap_or(Value::Null),
                jsonrpc_code::INVALID_REQUEST,
                "Invalid Request: 'jsonrpc' must be \"2.0\"",
                None,
            ));
        }

        // Validate id type if present (JSON-RPC 2.0 allows string, number, or null).
        if let Some(ref present_id) = id {
            if !matches!(
                present_id,
                Value::String(_) | Value::Number(_) | Value::Null
            ) {
                return Some(JsonRpcResponse::error(
                    Value::Null,
                    jsonrpc_code::INVALID_REQUEST,
                    "Invalid Request: 'id' must be a string, number, or null",
                    None,
                ));
            }
        }

        let method = match obj.get("method").and_then(Value::as_str) {
            Some(m) if !m.is_empty() => m,
            _ => {
                return Some(JsonRpcResponse::error(
                    id.unwrap_or(Value::Null),
                    jsonrpc_code::INVALID_REQUEST,
                    "Invalid Request: missing or invalid 'method'",
                    None,
                ));
            }
        };

        let params = obj.get("params");

        // Notifications have no `id` field and MUST NOT produce a JSON-RPC response.
        if id.is_none() {
            match method {
                "notifications/initialized" | "notifications/cancelled" => {
                    tracing::debug!(method, "processed MCP notification");
                }
                other if other.starts_with("notifications/") => {
                    tracing::debug!(method = other, "ignored unknown MCP notification");
                }
                other => {
                    tracing::warn!(method = other, "ignored unknown JSON-RPC notification");
                }
            }
            return None;
        }

        let req_id = id.expect("checked Some above");

        let response = match method {
            "initialize" => self.handle_initialize(req_id, params),
            "notifications/initialized" => JsonRpcResponse::success(req_id, json!({})),
            "ping" => JsonRpcResponse::success(req_id, json!({})),
            "tools/list" => self.handle_tools_list(req_id, params),
            "tools/call" => self.handle_tools_call(req_id, params).await,
            other => JsonRpcResponse::error(
                req_id,
                jsonrpc_code::METHOD_NOT_FOUND,
                format!("Method not found: '{other}'"),
                None,
            ),
        };

        Some(response)
    }

    fn handle_initialize(&self, id: Value, params: Option<&Value>) -> JsonRpcResponse {
        let negotiated_version = params
            .and_then(Value::as_object)
            .and_then(|p| p.get("protocolVersion"))
            .and_then(Value::as_str)
            .filter(|v| SUPPORTED_PROTOCOL_VERSIONS.contains(v))
            .unwrap_or(DEFAULT_PROTOCOL_VERSION);

        JsonRpcResponse::success(
            id,
            json!({
                "protocolVersion": negotiated_version,
                "capabilities": {
                    "tools": {
                        "listChanged": false
                    }
                },
                "serverInfo": {
                    "name": self.server_name,
                    "version": self.server_version
                }
            }),
        )
    }

    fn handle_tools_list(&self, id: Value, params: Option<&Value>) -> JsonRpcResponse {
        if let Some(p) = params {
            if !p.is_object() {
                return JsonRpcResponse::error(
                    id,
                    jsonrpc_code::INVALID_PARAMS,
                    "Invalid params: 'params' for tools/list must be an object",
                    None,
                );
            }
        }

        let tools = tool_definitions();
        JsonRpcResponse::success(id, json!({ "tools": tools }))
    }

    async fn handle_tools_call(&self, id: Value, params: Option<&Value>) -> JsonRpcResponse {
        let params_obj = match params.and_then(Value::as_object) {
            Some(obj) => obj,
            None => {
                return JsonRpcResponse::error(
                    id,
                    jsonrpc_code::INVALID_PARAMS,
                    "Invalid params: tools/call requires a JSON object",
                    None,
                );
            }
        };

        for key in params_obj.keys() {
            if !matches!(key.as_str(), "name" | "arguments" | "_meta") {
                return JsonRpcResponse::error(
                    id,
                    jsonrpc_code::INVALID_PARAMS,
                    format!("Invalid params: unexpected field '{key}' in tools/call"),
                    None,
                );
            }
        }

        let tool_name = match params_obj.get("name").and_then(Value::as_str) {
            Some(n) if !n.trim().is_empty() => n,
            _ => {
                return JsonRpcResponse::error(
                    id,
                    jsonrpc_code::INVALID_PARAMS,
                    "Invalid params: missing or invalid tool 'name'",
                    None,
                );
            }
        };

        let validated = match validate_tool_call(tool_name, params_obj.get("arguments")) {
            Ok(call) => call,
            Err(err) => {
                return JsonRpcResponse::error(
                    id,
                    jsonrpc_code::INVALID_PARAMS,
                    format!("Invalid params: {err}"),
                    None,
                );
            }
        };

        let backend = Arc::clone(&self.backend);
        let outcome =
            tokio::task::spawn_blocking(move || dispatch_to_backend(&*backend, validated)).await;

        match outcome {
            Ok(Ok(payload)) => {
                let text = serde_json::to_string(&payload).unwrap_or_else(|_| "{}".to_owned());
                JsonRpcResponse::success(
                    id,
                    json!({
                        "isError": false,
                        "content": [
                            {
                                "type": "text",
                                "text": text
                            }
                        ],
                        "structuredContent": payload
                    }),
                )
            }
            Ok(Err(backend_err)) => {
                let err_payload = backend_err.to_tool_error_payload();
                let err_json = serde_json::to_value(&err_payload)
                    .expect("ToolErrorPayload serialization is infallible");
                let text = serde_json::to_string(&err_payload)
                    .expect("ToolErrorPayload serialization is infallible");

                JsonRpcResponse::success(
                    id,
                    json!({
                        "isError": true,
                        "content": [
                            {
                                "type": "text",
                                "text": text
                            }
                        ],
                        "structuredContent": err_json
                    }),
                )
            }
            Err(join_err) => JsonRpcResponse::error(
                id,
                jsonrpc_code::INTERNAL_ERROR,
                format!("Internal error: backend task panicked or was cancelled: {join_err}"),
                None,
            ),
        }
    }
}

fn dispatch_to_backend(
    backend: &dyn PrismBackend,
    call: ValidatedToolCall,
) -> Result<Value, McpBackendError> {
    let serialized = match call {
        ValidatedToolCall::ListTargets => serde_json::to_value(backend.list_targets()?),
        ValidatedToolCall::ReadPage(input) => serde_json::to_value(backend.read_page(input)?),
        ValidatedToolCall::Act(input) => serde_json::to_value(backend.act(input)?),
        ValidatedToolCall::SidePanelControl(input) => {
            serde_json::to_value(backend.sidepanel_control(input)?)
        }
        ValidatedToolCall::ShieldsControl(input) => {
            serde_json::to_value(backend.shields_control(input)?)
        }
        ValidatedToolCall::RunDsl(input) => serde_json::to_value(backend.run_dsl(input)?),
    };

    serialized.map_err(|err| McpBackendError::Internal(format!("serialization error: {err}")))
}
