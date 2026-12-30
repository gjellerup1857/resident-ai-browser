//! Optional MCP extension engine for Project Prism:
//! 1. Zero-Code Web-to-MCP custom DSL tools (`CustomDslToolSpec`, `CustomToolRegistry`) loaded
//!    safely from `~/.prism/custom_mcp_tools.json` (or a configured path) and executed strictly
//!    through `PrismBackend::run_dsl` (`prism-dsl` static verifier + Zero-AI + Red-tier gate).
//! 2. Frontend live debugging & DOM subscription tools (`prism_debug_console`,
//!    `prism_debug_network`, `prism_capture_screenshot`, `prism_subscribe_dom`,
//!    `prism_unsubscribe_dom`), gated behind opt-in [`crate::McpServerConfig::with_extensions`].
//!
//! # Security Invariants
//! - Custom tools MUST NEVER shadow the 6 core contract tools, the 5 built-in extension tools,
//!   or any security-policy mutation tool name.
//! - Every `{{param}}` placeholder inside a custom tool's `dsl_template` MUST reside strictly
//!   inside a double-quoted DSL string literal and is escaped identically to `prism-dsl`'s lexer,
//!   preventing DSL statement injection.
//! - Network debug payloads never carry `Cookie` / `Authorization` headers and strictly redact
//!   sensitive query parameters and URL userinfo.

use std::collections::{HashMap, HashSet};
use std::fs::{self, OpenOptions};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::RwLock;
use std::time::SystemTime;

use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use url::Url;

use crate::error::McpBackendError;
use crate::schema::{
    is_forbidden_security_tool_name, McpToolDefinition, ValidationError, ALLOWED_TOOL_NAMES,
    DEFAULT_DSL_MAX_STEPS, MAX_DSL_MAX_STEPS, MIN_DSL_MAX_STEPS,
};
use crate::subscriptions::{
    DomSubscriptionSpec, DEFAULT_DOM_DEBOUNCE_MS, MAX_DOM_DEBOUNCE_MS, MIN_DOM_DEBOUNCE_MS,
};
use crate::types::RunDslInput;

/// Built-in MCP extension tool names enabled when `McpServerConfig::extensions_enabled` is `true`.
pub const EXTENSION_TOOL_NAMES: [&str; 10] = [
    "prism_debug_console",
    "prism_debug_network",
    "prism_capture_screenshot",
    "prism_subscribe_dom",
    "prism_unsubscribe_dom",
    "prism_editor_write",
    "prism_wait_for",
    "prism_read_console_and_errors",
    "prism_screenshot_viewport",
    "prism_open_tab",
];

/// Maximum number of console or network records returned in a single debug tool call.
pub const MAX_DEBUG_LOG_LIMIT: usize = 200;
/// Default number of console or network records returned when `limit` is omitted.
pub const DEFAULT_DEBUG_LOG_LIMIT: usize = 50;
/// Maximum allowed CSS selector byte length for screenshot / DOM subscription tools.
pub const MAX_CSS_SELECTOR_BYTES: usize = 512;
/// Maximum UTF-8 byte length permitted for `prism_editor_write` content (512 KiB).
pub const MAX_EDITOR_WRITE_CONTENT_BYTES: usize = 512 * 1024;
/// Minimum `network_idle_ms` for `prism_wait_for`.
pub const MIN_WAIT_NETWORK_IDLE_MS: u32 = 100;
/// Maximum `network_idle_ms` for `prism_wait_for`.
pub const MAX_WAIT_NETWORK_IDLE_MS: u32 = 10_000;
/// Minimum `timeout_ms` for `prism_wait_for`.
pub const MIN_WAIT_TIMEOUT_MS: u32 = 100;
/// Default `timeout_ms` for `prism_wait_for`.
pub const DEFAULT_WAIT_TIMEOUT_MS: u32 = 5_000;
/// Hard ceiling `timeout_ms` for `prism_wait_for`.
pub const MAX_WAIT_TIMEOUT_MS: u32 = 15_000;
/// Maximum UTF-8 byte length for `prism_wait_for` text/role/label matchers.
pub const MAX_WAIT_CONDITION_TEXT_BYTES: usize = 512;
/// Minimum compression quality for `prism_screenshot_viewport`.
pub const MIN_SCREENSHOT_QUALITY: u8 = 10;
/// Default compression quality for `prism_screenshot_viewport`.
pub const DEFAULT_SCREENSHOT_QUALITY: u8 = 75;
/// Maximum compression quality for `prism_screenshot_viewport`.
pub const MAX_SCREENSHOT_QUALITY: u8 = 95;
/// Minimum viewport screenshot width for `prism_screenshot_viewport`.
pub const MIN_SCREENSHOT_MAX_WIDTH: u32 = 320;
/// Default viewport screenshot width for `prism_screenshot_viewport`.
pub const DEFAULT_SCREENSHOT_MAX_WIDTH: u32 = 1280;
/// Maximum viewport screenshot width for `prism_screenshot_viewport`.
pub const MAX_SCREENSHOT_MAX_WIDTH: u32 = 1920;
/// Maximum allowed custom DSL tool file size (1 MiB).
pub const MAX_CUSTOM_TOOLS_FILE_BYTES: u64 = 1024 * 1024;
/// Maximum number of custom Web-to-MCP tools permitted in a registry.
pub const MAX_CUSTOM_TOOLS_COUNT: usize = 128;
/// Maximum UTF-8 byte length of any single custom tool parameter value.
pub const MAX_CUSTOM_PARAM_VALUE_BYTES: usize = 4096;

/// Console severity filter accepted by `prism_debug_console`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ConsoleLevelFilter {
    #[default]
    All,
    Error,
    Warn,
    Info,
    Log,
    Debug,
}

impl ConsoleLevelFilter {
    pub fn matches_level(self, level: &str) -> bool {
        match self {
            Self::All => true,
            Self::Error => level.eq_ignore_ascii_case("error"),
            Self::Warn => {
                level.eq_ignore_ascii_case("warn") || level.eq_ignore_ascii_case("warning")
            }
            Self::Info => level.eq_ignore_ascii_case("info"),
            Self::Log => level.eq_ignore_ascii_case("log"),
            Self::Debug => level.eq_ignore_ascii_case("debug"),
        }
    }
}

/// Validated input for `prism_debug_console`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DebugConsoleInput {
    pub target_id: String,
    pub level: ConsoleLevelFilter,
    pub limit: usize,
}

/// Single console message captured from a browser tab.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConsoleLogEntry {
    pub level: String,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub line: Option<u32>,
    pub timestamp_ms: u64,
}

/// Output payload for `prism_debug_console`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DebugConsoleOutput {
    pub target_id: String,
    pub entries: Vec<ConsoleLogEntry>,
    pub truncated: bool,
}

/// Validated input for `prism_debug_network`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DebugNetworkInput {
    pub target_id: String,
    pub failed_only: bool,
    pub limit: usize,
}

/// Single sanitized network failure record captured from a browser tab.
///
/// Security invariant: Intentionally omits request/response headers so `Cookie` and
/// `Authorization` credentials can never be exposed over MCP.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NetworkRequestRecord {
    pub method: String,
    pub url: String,
    pub resource_type: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status_code: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error_text: Option<String>,
    pub timestamp_ms: u64,
}

/// Output payload for `prism_debug_network`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DebugNetworkOutput {
    pub target_id: String,
    pub requests: Vec<NetworkRequestRecord>,
    pub truncated: bool,
}

/// Validated input for `prism_capture_screenshot`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CaptureScreenshotInput {
    pub target_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selector: Option<String>,
    pub full_page: bool,
}

/// Output payload for `prism_capture_screenshot`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CaptureScreenshotOutput {
    pub target_id: String,
    pub mime_type: String,
    pub data_base64: String,
    pub width: u32,
    pub height: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selector: Option<String>,
}

/// Validated input for `prism_subscribe_dom`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SubscribeDomInput {
    pub target_id: String,
    pub selector: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text_contains: Option<String>,
    pub debounce_ms: u32,
}

/// Output payload for `prism_subscribe_dom`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SubscribeDomOutput {
    pub subscription_id: String,
    pub target_id: String,
    pub selector: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text_contains: Option<String>,
    pub debounce_ms: u32,
    pub active: bool,
}

/// Validated input for `prism_unsubscribe_dom`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UnsubscribeDomInput {
    pub subscription_id: String,
}

/// Output payload for `prism_unsubscribe_dom`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UnsubscribeDomOutput {
    pub subscription_id: String,
    pub removed: bool,
}

/// Write strategy for `prism_editor_write`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EditorWriteMode {
    #[default]
    ReplaceAll,
    InsertAtCursor,
    PasteClipboard,
}

/// Validated input for `prism_editor_write`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EditorWriteInput {
    pub target_id: String,
    pub axtree_rev: u64,
    pub content: String,
    pub mode: EditorWriteMode,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub node_id: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_origin: Option<String>,
}

/// Output payload for `prism_editor_write`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EditorWriteOutput {
    pub target_id: String,
    pub executed: bool,
    pub mode: EditorWriteMode,
    pub bytes_written: usize,
    pub new_axtree_rev: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}

/// Validated input for `prism_wait_for`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WaitForInput {
    pub target_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub role: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub network_idle_ms: Option<u32>,
    pub timeout_ms: u32,
}

/// Output payload for `prism_wait_for`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WaitForOutput {
    pub target_id: String,
    pub matched: bool,
    pub elapsed_ms: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub matched_condition: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub axtree_rev: Option<u64>,
}

/// Validated input for `prism_read_console_and_errors`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReadConsoleAndErrorsInput {
    pub target_id: String,
    pub limit: usize,
    pub include_warnings: bool,
}

/// Combined sanitized console/exception + failed network payload for `prism_read_console_and_errors`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReadConsoleAndErrorsOutput {
    pub target_id: String,
    pub console_errors: Vec<ConsoleLogEntry>,
    pub failed_requests: Vec<NetworkRequestRecord>,
    pub truncated: bool,
}

/// Image format for `prism_screenshot_viewport`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ScreenshotFormat {
    #[default]
    Jpeg,
    Webp,
    Png,
}

impl ScreenshotFormat {
    pub const fn mime_type(self) -> &'static str {
        match self {
            Self::Jpeg => "image/jpeg",
            Self::Webp => "image/webp",
            Self::Png => "image/png",
        }
    }
}

/// Validated input for `prism_screenshot_viewport`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScreenshotViewportInput {
    pub target_id: String,
    pub format: ScreenshotFormat,
    pub quality: u8,
    pub max_width: u32,
}

/// Output payload for `prism_screenshot_viewport`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScreenshotViewportOutput {
    pub target_id: String,
    pub mime_type: String,
    pub data_base64: String,
    pub width: u32,
    pub height: u32,
}

/// Validated input for `prism_open_tab`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OpenTabInput {
    pub url: String,
    pub activate: bool,
}

/// Output returned by `prism_open_tab`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OpenTabOutput {
    pub target_id: String,
    pub url: String,
    pub title: String,
    pub is_active: bool,
}

/// Parsed invocation targeting one of the 10 built-in extension tools.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ValidatedExtensionToolCall {
    DebugConsole(DebugConsoleInput),
    DebugNetwork(DebugNetworkInput),
    CaptureScreenshot(CaptureScreenshotInput),
    SubscribeDom(SubscribeDomInput),
    UnsubscribeDom(UnsubscribeDomInput),
    EditorWrite(EditorWriteInput),
    WaitFor(WaitForInput),
    ReadConsoleAndErrors(ReadConsoleAndErrorsInput),
    ScreenshotViewport(ScreenshotViewportInput),
    OpenTab(OpenTabInput),
}

/// Optional backend trait providing live browser debugging, web IDE editing, waiting, and
/// screenshot capabilities (typically implemented by
/// [`crate::session_bridge::AuthenticatedSessionBridgeClient`] or a live macOS CEF bridge).
pub trait PrismExtensionBackend: Send + Sync + 'static {
    fn debug_console(
        &self,
        input: DebugConsoleInput,
    ) -> Result<DebugConsoleOutput, McpBackendError> {
        Ok(DebugConsoleOutput {
            target_id: input.target_id,
            entries: Vec::new(),
            truncated: false,
        })
    }

    fn debug_network(
        &self,
        input: DebugNetworkInput,
    ) -> Result<DebugNetworkOutput, McpBackendError> {
        Ok(DebugNetworkOutput {
            target_id: input.target_id,
            requests: Vec::new(),
            truncated: false,
        })
    }

    fn capture_screenshot(
        &self,
        input: CaptureScreenshotInput,
    ) -> Result<CaptureScreenshotOutput, McpBackendError> {
        Err(McpBackendError::Internal(format!(
            "live screenshot capture for target '{}' requires an active Prism browser session bridge",
            input.target_id
        )))
    }

    fn subscribe_dom(
        &self,
        _input: SubscribeDomInput,
    ) -> Result<Option<DomSubscriptionSpec>, McpBackendError> {
        Ok(None)
    }

    fn unsubscribe_dom(&self, _subscription_id: &str) -> Result<bool, McpBackendError> {
        Ok(false)
    }

    fn editor_write(&self, input: EditorWriteInput) -> Result<EditorWriteOutput, McpBackendError> {
        Err(McpBackendError::Internal(format!(
            "live editor write for target '{}' requires an active Prism browser session bridge",
            input.target_id
        )))
    }

    fn wait_for(&self, input: WaitForInput) -> Result<WaitForOutput, McpBackendError> {
        Err(McpBackendError::Internal(format!(
            "live wait_for for target '{}' requires an active Prism browser session bridge",
            input.target_id
        )))
    }

    fn read_console_and_errors(
        &self,
        input: ReadConsoleAndErrorsInput,
    ) -> Result<ReadConsoleAndErrorsOutput, McpBackendError> {
        let console_level = if input.include_warnings {
            ConsoleLevelFilter::All
        } else {
            ConsoleLevelFilter::Error
        };
        let console = self.debug_console(DebugConsoleInput {
            target_id: input.target_id.clone(),
            level: console_level,
            limit: input.limit,
        })?;
        let network = self.debug_network(DebugNetworkInput {
            target_id: input.target_id.clone(),
            failed_only: true,
            limit: input.limit,
        })?;
        Ok(sanitize_console_and_errors_output(
            ReadConsoleAndErrorsOutput {
                target_id: input.target_id,
                console_errors: console.entries,
                failed_requests: network.requests,
                truncated: console.truncated || network.truncated,
            },
            input.include_warnings,
            input.limit,
        ))
    }

    fn screenshot_viewport(
        &self,
        input: ScreenshotViewportInput,
    ) -> Result<ScreenshotViewportOutput, McpBackendError> {
        let shot = self.capture_screenshot(CaptureScreenshotInput {
            target_id: input.target_id,
            selector: None,
            full_page: false,
        })?;
        Ok(ScreenshotViewportOutput {
            target_id: shot.target_id,
            mime_type: shot.mime_type,
            data_base64: shot.data_base64,
            width: shot.width,
            height: shot.height,
        })
    }

    fn open_tab(&self, input: OpenTabInput) -> Result<OpenTabOutput, McpBackendError> {
        Err(McpBackendError::Internal(format!(
            "opening a new browser tab for '{}' requires an active Prism browser session bridge",
            input.url
        )))
    }
}

/// Default fallback extension backend when running standalone without a live browser bridge.
#[derive(Debug, Default, Clone, Copy)]
pub struct NoopExtensionBackend;

impl PrismExtensionBackend for NoopExtensionBackend {}

/// Returns the 9 built-in MCP extension tool definitions (with `additionalProperties: false` and
/// MCP 2026 standard tool annotations).
pub fn extension_tool_definitions() -> Vec<McpToolDefinition> {
    vec![
        McpToolDefinition {
            name: "prism_debug_console".to_owned(),
            description: "Read recent browser console logs (errors, warnings, logs) from a non-Zero-AI tab."
                .to_owned(),
            input_schema: json!({
                "type": "object",
                "additionalProperties": false,
                "required": ["target_id"],
                "properties": {
                    "target_id": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Target identifier from prism_list_targets."
                    },
                    "level": {
                        "type": "string",
                        "enum": ["all", "error", "warn", "info", "log", "debug"],
                        "default": "all"
                    },
                    "limit": {
                        "type": "integer",
                        "minimum": 1,
                        "maximum": MAX_DEBUG_LOG_LIMIT,
                        "default": DEFAULT_DEBUG_LOG_LIMIT
                    }
                }
            }),
            output_schema: None,
            annotations: Some(json!({
                "riskTier": "green",
                "extension": true,
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": true
            })),
        },
        McpToolDefinition {
            name: "prism_debug_network".to_owned(),
            description: "Read failed network requests (HTTP >= 400 or network errors) from a non-Zero-AI tab with credentials and sensitive query tokens redacted."
                .to_owned(),
            input_schema: json!({
                "type": "object",
                "additionalProperties": false,
                "required": ["target_id"],
                "properties": {
                    "target_id": {
                        "type": "string",
                        "minLength": 1
                    },
                    "failed_only": {
                        "type": "boolean",
                        "default": true
                    },
                    "limit": {
                        "type": "integer",
                        "minimum": 1,
                        "maximum": MAX_DEBUG_LOG_LIMIT,
                        "default": DEFAULT_DEBUG_LOG_LIMIT
                    }
                }
            }),
            output_schema: None,
            annotations: Some(json!({
                "riskTier": "green",
                "extension": true,
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": true
            })),
        },
        McpToolDefinition {
            name: "prism_capture_screenshot".to_owned(),
            description: "Capture a real Chromium GPU screenshot (returned as native MCP image content) of a non-Zero-AI tab viewport or matching CSS selector. Essential for <canvas>-rendered web apps such as Lark Sheets, Google Sheets, Excel Online, Figma, or visual inspection."
                .to_owned(),
            input_schema: json!({
                "type": "object",
                "additionalProperties": false,
                "required": ["target_id"],
                "properties": {
                    "target_id": {
                        "type": "string",
                        "minLength": 1
                    },
                    "selector": {
                        "type": "string",
                        "minLength": 1,
                        "maxLength": MAX_CSS_SELECTOR_BYTES
                    },
                    "full_page": {
                        "type": "boolean",
                        "default": false
                    }
                }
            }),
            output_schema: None,
            annotations: Some(json!({
                "riskTier": "green",
                "extension": true,
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": true
            })),
        },
        McpToolDefinition {
            name: "prism_subscribe_dom".to_owned(),
            description: "Subscribe to DOM mutations or text matches for a CSS selector on a non-Zero-AI tab and receive notifications/prism/dom_changed pushes."
                .to_owned(),
            input_schema: json!({
                "type": "object",
                "additionalProperties": false,
                "required": ["target_id", "selector"],
                "properties": {
                    "target_id": {
                        "type": "string",
                        "minLength": 1
                    },
                    "selector": {
                        "type": "string",
                        "minLength": 1,
                        "maxLength": MAX_CSS_SELECTOR_BYTES
                    },
                    "text_contains": {
                        "type": "string",
                        "minLength": 1,
                        "maxLength": 256
                    },
                    "debounce_ms": {
                        "type": "integer",
                        "minimum": MIN_DOM_DEBOUNCE_MS,
                        "maximum": MAX_DOM_DEBOUNCE_MS,
                        "default": DEFAULT_DOM_DEBOUNCE_MS
                    }
                }
            }),
            output_schema: None,
            annotations: Some(json!({
                "riskTier": "green",
                "extension": true,
                "readOnlyHint": false,
                "destructiveHint": false,
                "idempotentHint": false,
                "openWorldHint": true
            })),
        },
        McpToolDefinition {
            name: "prism_unsubscribe_dom".to_owned(),
            description: "Cancel an active DOM mutation subscription created by prism_subscribe_dom."
                .to_owned(),
            input_schema: json!({
                "type": "object",
                "additionalProperties": false,
                "required": ["subscription_id"],
                "properties": {
                    "subscription_id": {
                        "type": "string",
                        "minLength": 1
                    }
                }
            }),
            output_schema: None,
            annotations: Some(json!({
                "riskTier": "green",
                "extension": true,
                "readOnlyHint": false,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false
            })),
        },
        McpToolDefinition {
            name: "prism_editor_write".to_owned(),
            description: "Write multi-line code or text cleanly into a web IDE or rich editor (Monaco, CodeMirror, textarea, contenteditable) with axtree_rev lock and Taint/Zero-AI protection."
                .to_owned(),
            input_schema: json!({
                "type": "object",
                "additionalProperties": false,
                "required": ["target_id", "axtree_rev", "content"],
                "properties": {
                    "target_id": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Target tab ID, '@active_tab', or '@sidepanel'."
                    },
                    "axtree_rev": {
                        "type": "integer",
                        "minimum": 1,
                        "description": "Revision lock from prism_read_page."
                    },
                    "content": {
                        "type": "string",
                        "maxLength": MAX_EDITOR_WRITE_CONTENT_BYTES,
                        "description": "Code or text payload to write (up to 512 KiB)."
                    },
                    "mode": {
                        "type": "string",
                        "enum": ["replace_all", "insert_at_cursor", "paste_clipboard"],
                        "default": "replace_all"
                    },
                    "node_id": {
                        "type": "integer",
                        "minimum": 1,
                        "description": "Optional distilled AXTree node_id of the target editor."
                    },
                    "source_origin": {
                        "type": "string",
                        "description": "Optional source origin for cross-origin Taint Tracking."
                    }
                }
            }),
            output_schema: None,
            annotations: Some(json!({
                "riskTier": "yellow",
                "extension": true,
                "readOnlyHint": false,
                "destructiveHint": false,
                "idempotentHint": false,
                "openWorldHint": true
            })),
        },
        McpToolDefinition {
            name: "prism_wait_for".to_owned(),
            description: "Wait until specified text, ARIA role/label, or network idle condition is met on a non-Zero-AI tab (bounded by timeout_ms <= 15000)."
                .to_owned(),
            input_schema: json!({
                "type": "object",
                "additionalProperties": false,
                "required": ["target_id"],
                "properties": {
                    "target_id": {
                        "type": "string",
                        "minLength": 1
                    },
                    "text": {
                        "type": "string",
                        "minLength": 1,
                        "maxLength": MAX_WAIT_CONDITION_TEXT_BYTES
                    },
                    "role": {
                        "type": "string",
                        "minLength": 1,
                        "maxLength": MAX_WAIT_CONDITION_TEXT_BYTES
                    },
                    "label": {
                        "type": "string",
                        "minLength": 1,
                        "maxLength": MAX_WAIT_CONDITION_TEXT_BYTES
                    },
                    "network_idle_ms": {
                        "type": "integer",
                        "minimum": MIN_WAIT_NETWORK_IDLE_MS,
                        "maximum": MAX_WAIT_NETWORK_IDLE_MS
                    },
                    "timeout_ms": {
                        "type": "integer",
                        "minimum": MIN_WAIT_TIMEOUT_MS,
                        "maximum": MAX_WAIT_TIMEOUT_MS,
                        "default": DEFAULT_WAIT_TIMEOUT_MS
                    }
                }
            }),
            output_schema: None,
            annotations: Some(json!({
                "riskTier": "green",
                "extension": true,
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": true
            })),
        },
        McpToolDefinition {
            name: "prism_read_console_and_errors".to_owned(),
            description: "Read merged, credential-redacted console errors, runtime exceptions, and failed network requests from a non-Zero-AI tab."
                .to_owned(),
            input_schema: json!({
                "type": "object",
                "additionalProperties": false,
                "required": ["target_id"],
                "properties": {
                    "target_id": {
                        "type": "string",
                        "minLength": 1
                    },
                    "limit": {
                        "type": "integer",
                        "minimum": 1,
                        "maximum": MAX_DEBUG_LOG_LIMIT,
                        "default": DEFAULT_DEBUG_LOG_LIMIT
                    },
                    "include_warnings": {
                        "type": "boolean",
                        "default": false
                    }
                }
            }),
            output_schema: None,
            annotations: Some(json!({
                "riskTier": "green",
                "extension": true,
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": true
            })),
        },
        McpToolDefinition {
            name: "prism_screenshot_viewport".to_owned(),
            description: "Capture a bandwidth-friendly real Chromium viewport screenshot (JPEG/WebP/PNG, returned as native MCP image content) of a non-Zero-AI tab without stealing focus. Recommended whenever prism_read_page reports <canvas>-rendered content (e.g. Lark Sheets, Google Sheets, Figma)."
                .to_owned(),
            input_schema: json!({
                "type": "object",
                "additionalProperties": false,
                "required": ["target_id"],
                "properties": {
                    "target_id": {
                        "type": "string",
                        "minLength": 1
                    },
                    "format": {
                        "type": "string",
                        "enum": ["jpeg", "webp", "png"],
                        "default": "jpeg"
                    },
                    "quality": {
                        "type": "integer",
                        "minimum": MIN_SCREENSHOT_QUALITY,
                        "maximum": MAX_SCREENSHOT_QUALITY,
                        "default": DEFAULT_SCREENSHOT_QUALITY
                    },
                    "max_width": {
                        "type": "integer",
                        "minimum": MIN_SCREENSHOT_MAX_WIDTH,
                        "maximum": MAX_SCREENSHOT_MAX_WIDTH,
                        "default": DEFAULT_SCREENSHOT_MAX_WIDTH
                    }
                }
            }),
            output_schema: None,
            annotations: Some(json!({
                "riskTier": "green",
                "extension": true,
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": true
            })),
        },
        McpToolDefinition {
            name: "prism_open_tab".to_owned(),
            description: "Open a new tab in the main Project Prism browser window and navigate it to a non-Zero-AI http/https URL."
                .to_owned(),
            input_schema: json!({
                "type": "object",
                "additionalProperties": false,
                "required": ["url"],
                "properties": {
                    "url": {
                        "type": "string",
                        "minLength": 1,
                        "description": "Destination http:// or https:// URL to open in the new main browser tab."
                    },
                    "activate": {
                        "type": "boolean",
                        "default": true,
                        "description": "Whether to switch focus to the newly created tab immediately (default: true)."
                    }
                }
            }),
            output_schema: None,
            annotations: Some(json!({
                "riskTier": "green",
                "extension": true,
                "readOnlyHint": false,
                "destructiveHint": false,
                "idempotentHint": false,
                "openWorldHint": true
            })),
        },
    ]
}

/// Validates a `tools/call` targeting one of the 9 built-in extension tools.
pub fn validate_extension_tool_call(
    name: &str,
    arguments: Option<&Value>,
) -> Result<ValidatedExtensionToolCall, ValidationError> {
    let empty = Map::new();
    let obj = match arguments {
        None => &empty,
        Some(Value::Object(map)) => map,
        Some(_) => {
            return Err(ValidationError(
                "tool 'arguments' must be a JSON object".to_owned(),
            ));
        }
    };

    match name {
        "prism_debug_console" => {
            reject_unknown_fields(obj, &["target_id", "level", "limit"])?;
            let target_id = require_non_empty_string(obj, "target_id")?;
            let level = match obj.get("level") {
                None => ConsoleLevelFilter::All,
                Some(v) => match v.as_str() {
                    Some("all") => ConsoleLevelFilter::All,
                    Some("error") => ConsoleLevelFilter::Error,
                    Some("warn") | Some("warning") => ConsoleLevelFilter::Warn,
                    Some("info") => ConsoleLevelFilter::Info,
                    Some("log") => ConsoleLevelFilter::Log,
                    Some("debug") => ConsoleLevelFilter::Debug,
                    _ => {
                        return Err(ValidationError(
                            "parameter 'level' must be one of: \"all\", \"error\", \"warn\", \"info\", \"log\", \"debug\""
                                .to_owned(),
                        ));
                    }
                },
            };
            let limit = parse_bounded_usize(
                obj.get("limit"),
                "limit",
                1,
                MAX_DEBUG_LOG_LIMIT,
                DEFAULT_DEBUG_LOG_LIMIT,
            )?;
            Ok(ValidatedExtensionToolCall::DebugConsole(
                DebugConsoleInput {
                    target_id,
                    level,
                    limit,
                },
            ))
        }
        "prism_debug_network" => {
            reject_unknown_fields(obj, &["target_id", "failed_only", "limit"])?;
            let target_id = require_non_empty_string(obj, "target_id")?;
            let failed_only = match obj.get("failed_only") {
                None => true,
                Some(v) => v.as_bool().ok_or_else(|| {
                    ValidationError("parameter 'failed_only' must be a boolean".to_owned())
                })?,
            };
            let limit = parse_bounded_usize(
                obj.get("limit"),
                "limit",
                1,
                MAX_DEBUG_LOG_LIMIT,
                DEFAULT_DEBUG_LOG_LIMIT,
            )?;
            Ok(ValidatedExtensionToolCall::DebugNetwork(
                DebugNetworkInput {
                    target_id,
                    failed_only,
                    limit,
                },
            ))
        }
        "prism_capture_screenshot" => {
            reject_unknown_fields(obj, &["target_id", "selector", "full_page"])?;
            let target_id = require_non_empty_string(obj, "target_id")?;
            let selector = match obj.get("selector") {
                None => None,
                Some(v) => {
                    let s = v.as_str().ok_or_else(|| {
                        ValidationError("parameter 'selector' must be a string".to_owned())
                    })?;
                    validate_selector(s)?;
                    Some(s.to_owned())
                }
            };
            let full_page = match obj.get("full_page") {
                None => false,
                Some(v) => v.as_bool().ok_or_else(|| {
                    ValidationError("parameter 'full_page' must be a boolean".to_owned())
                })?,
            };
            Ok(ValidatedExtensionToolCall::CaptureScreenshot(
                CaptureScreenshotInput {
                    target_id,
                    selector,
                    full_page,
                },
            ))
        }
        "prism_subscribe_dom" => {
            reject_unknown_fields(
                obj,
                &["target_id", "selector", "text_contains", "debounce_ms"],
            )?;
            let target_id = require_non_empty_string(obj, "target_id")?;
            let selector = require_non_empty_string(obj, "selector")?;
            validate_selector(&selector)?;
            let text_contains = match obj.get("text_contains") {
                None => None,
                Some(v) => {
                    let s = v.as_str().ok_or_else(|| {
                        ValidationError("parameter 'text_contains' must be a string".to_owned())
                    })?;
                    if s.trim().is_empty() || s.len() > 256 || s.chars().any(char::is_control) {
                        return Err(ValidationError(
                            "parameter 'text_contains' must be a non-empty string (<= 256 bytes, no control chars)"
                                .to_owned(),
                        ));
                    }
                    Some(s.to_owned())
                }
            };
            let debounce_ms = parse_bounded_usize(
                obj.get("debounce_ms"),
                "debounce_ms",
                MIN_DOM_DEBOUNCE_MS as usize,
                MAX_DOM_DEBOUNCE_MS as usize,
                DEFAULT_DOM_DEBOUNCE_MS as usize,
            )? as u32;
            Ok(ValidatedExtensionToolCall::SubscribeDom(
                SubscribeDomInput {
                    target_id,
                    selector,
                    text_contains,
                    debounce_ms,
                },
            ))
        }
        "prism_unsubscribe_dom" => {
            reject_unknown_fields(obj, &["subscription_id"])?;
            let subscription_id = require_non_empty_string(obj, "subscription_id")?;
            Ok(ValidatedExtensionToolCall::UnsubscribeDom(
                UnsubscribeDomInput { subscription_id },
            ))
        }
        "prism_editor_write" => {
            reject_unknown_fields(
                obj,
                &[
                    "target_id",
                    "axtree_rev",
                    "content",
                    "mode",
                    "node_id",
                    "source_origin",
                ],
            )?;
            let target_id = require_non_empty_string(obj, "target_id")?;
            let axtree_rev = parse_required_u64_min(obj, "axtree_rev", 1)?;
            let content_val = obj.get("content").ok_or_else(|| {
                ValidationError("missing required parameter 'content'".to_owned())
            })?;
            let content = content_val.as_str().ok_or_else(|| {
                ValidationError("parameter 'content' must be a string".to_owned())
            })?;
            if content.len() > MAX_EDITOR_WRITE_CONTENT_BYTES {
                return Err(ValidationError(format!(
                    "parameter 'content' exceeds maximum size ({MAX_EDITOR_WRITE_CONTENT_BYTES} bytes)"
                )));
            }
            let mode = match obj.get("mode") {
                None => EditorWriteMode::ReplaceAll,
                Some(v) => match v.as_str() {
                    Some("replace_all") => EditorWriteMode::ReplaceAll,
                    Some("insert_at_cursor") => EditorWriteMode::InsertAtCursor,
                    Some("paste_clipboard") => EditorWriteMode::PasteClipboard,
                    _ => {
                        return Err(ValidationError(
                            "parameter 'mode' must be one of: \"replace_all\", \"insert_at_cursor\", \"paste_clipboard\""
                                .to_owned(),
                        ));
                    }
                },
            };
            let node_id = match obj.get("node_id") {
                None => None,
                Some(v) => {
                    let parsed = parse_exact_integer(v, "node_id")?;
                    if parsed < 1 || parsed > i128::from(u32::MAX) {
                        return Err(ValidationError(format!(
                            "parameter 'node_id' must be an integer >= 1, got {parsed}"
                        )));
                    }
                    Some(parsed as u32)
                }
            };
            let source_origin = match obj.get("source_origin") {
                None => None,
                Some(v) => Some(
                    v.as_str()
                        .ok_or_else(|| {
                            ValidationError("parameter 'source_origin' must be a string".to_owned())
                        })?
                        .to_owned(),
                ),
            };
            Ok(ValidatedExtensionToolCall::EditorWrite(EditorWriteInput {
                target_id,
                axtree_rev,
                content: content.to_owned(),
                mode,
                node_id,
                source_origin,
            }))
        }
        "prism_wait_for" => {
            reject_unknown_fields(
                obj,
                &[
                    "target_id",
                    "text",
                    "role",
                    "label",
                    "network_idle_ms",
                    "timeout_ms",
                ],
            )?;
            let target_id = require_non_empty_string(obj, "target_id")?;
            let text = parse_optional_wait_matcher(obj, "text")?;
            let role = parse_optional_wait_matcher(obj, "role")?;
            let label = parse_optional_wait_matcher(obj, "label")?;
            let network_idle_ms = match obj.get("network_idle_ms") {
                None => None,
                Some(v) => {
                    let parsed = parse_exact_integer(v, "network_idle_ms")?;
                    if !(i128::from(MIN_WAIT_NETWORK_IDLE_MS)
                        ..=i128::from(MAX_WAIT_NETWORK_IDLE_MS))
                        .contains(&parsed)
                    {
                        return Err(ValidationError(format!(
                            "parameter 'network_idle_ms' must be between {MIN_WAIT_NETWORK_IDLE_MS} and {MAX_WAIT_NETWORK_IDLE_MS}, got {parsed}"
                        )));
                    }
                    Some(parsed as u32)
                }
            };
            if text.is_none() && role.is_none() && label.is_none() && network_idle_ms.is_none() {
                return Err(ValidationError(
                    "prism_wait_for requires at least one condition: 'text', 'role', 'label', or 'network_idle_ms'"
                        .to_owned(),
                ));
            }
            let timeout_ms = parse_bounded_usize(
                obj.get("timeout_ms"),
                "timeout_ms",
                MIN_WAIT_TIMEOUT_MS as usize,
                MAX_WAIT_TIMEOUT_MS as usize,
                DEFAULT_WAIT_TIMEOUT_MS as usize,
            )? as u32;
            Ok(ValidatedExtensionToolCall::WaitFor(WaitForInput {
                target_id,
                text,
                role,
                label,
                network_idle_ms,
                timeout_ms,
            }))
        }
        "prism_read_console_and_errors" => {
            reject_unknown_fields(obj, &["target_id", "limit", "include_warnings"])?;
            let target_id = require_non_empty_string(obj, "target_id")?;
            let limit = parse_bounded_usize(
                obj.get("limit"),
                "limit",
                1,
                MAX_DEBUG_LOG_LIMIT,
                DEFAULT_DEBUG_LOG_LIMIT,
            )?;
            let include_warnings = match obj.get("include_warnings") {
                None => false,
                Some(v) => v.as_bool().ok_or_else(|| {
                    ValidationError("parameter 'include_warnings' must be a boolean".to_owned())
                })?,
            };
            Ok(ValidatedExtensionToolCall::ReadConsoleAndErrors(
                ReadConsoleAndErrorsInput {
                    target_id,
                    limit,
                    include_warnings,
                },
            ))
        }
        "prism_screenshot_viewport" => {
            reject_unknown_fields(obj, &["target_id", "format", "quality", "max_width"])?;
            let target_id = require_non_empty_string(obj, "target_id")?;
            let format = match obj.get("format") {
                None => ScreenshotFormat::Jpeg,
                Some(v) => match v.as_str() {
                    Some("jpeg") => ScreenshotFormat::Jpeg,
                    Some("webp") => ScreenshotFormat::Webp,
                    Some("png") => ScreenshotFormat::Png,
                    _ => {
                        return Err(ValidationError(
                            "parameter 'format' must be one of: \"jpeg\", \"webp\", \"png\""
                                .to_owned(),
                        ));
                    }
                },
            };
            let quality = parse_bounded_usize(
                obj.get("quality"),
                "quality",
                MIN_SCREENSHOT_QUALITY as usize,
                MAX_SCREENSHOT_QUALITY as usize,
                DEFAULT_SCREENSHOT_QUALITY as usize,
            )? as u8;
            let max_width = parse_bounded_usize(
                obj.get("max_width"),
                "max_width",
                MIN_SCREENSHOT_MAX_WIDTH as usize,
                MAX_SCREENSHOT_MAX_WIDTH as usize,
                DEFAULT_SCREENSHOT_MAX_WIDTH as usize,
            )? as u32;
            Ok(ValidatedExtensionToolCall::ScreenshotViewport(
                ScreenshotViewportInput {
                    target_id,
                    format,
                    quality,
                    max_width,
                },
            ))
        }
        "prism_open_tab" => {
            reject_unknown_fields(obj, &["url", "activate"])?;
            let raw_url = match obj.get("url") {
                Some(Value::String(s)) if !s.trim().is_empty() => s.as_str(),
                _ => {
                    return Err(ValidationError(
                        "parameter 'url' must be a non-empty string".to_owned(),
                    ));
                }
            };
            let url = raw_url.trim();
            if url.len() > 2048 || url.bytes().any(|b| b < 0x20 || b == 0x7F) {
                return Err(ValidationError(
                    "parameter 'url' contains invalid characters or exceeds 2048 bytes".to_owned(),
                ));
            }
            if !url.eq_ignore_ascii_case("about:blank") {
                let parsed = Url::parse(url).map_err(|_| {
                    ValidationError(
                        "parameter 'url' must be a valid http:// or https:// URL".to_owned(),
                    )
                })?;
                if !matches!(parsed.scheme(), "http" | "https") || parsed.host_str().is_none() {
                    return Err(ValidationError(
                        "parameter 'url' must use http:// or https:// with a valid host".to_owned(),
                    ));
                }
            }
            let activate = match obj.get("activate") {
                None => true,
                Some(Value::Bool(b)) => *b,
                Some(_) => {
                    return Err(ValidationError(
                        "parameter 'activate' must be a boolean".to_owned(),
                    ));
                }
            };
            Ok(ValidatedExtensionToolCall::OpenTab(OpenTabInput {
                url: url.to_owned(),
                activate,
            }))
        }
        other => Err(ValidationError(format!("unknown extension tool '{other}'"))),
    }
}

/// Filters and clamps console output entries according to the validated request.
pub fn sanitize_console_output(
    mut output: DebugConsoleOutput,
    filter: ConsoleLevelFilter,
    limit: usize,
) -> DebugConsoleOutput {
    output.entries.retain(|e| filter.matches_level(&e.level));
    if output.entries.len() > limit {
        let start = output.entries.len() - limit;
        output.entries.drain(..start);
        output.truncated = true;
    }
    for entry in &mut output.entries {
        entry.message = redact_inline_credentials(&entry.message);
    }
    output
}

/// Sanitizes network failure output so credentials, `Authorization`/`Cookie` tokens, URL userinfo,
/// and sensitive query parameters can never leak over MCP.
pub fn sanitize_network_output(
    mut output: DebugNetworkOutput,
    failed_only: bool,
    limit: usize,
) -> DebugNetworkOutput {
    if failed_only {
        output.requests.retain(|req| {
            req.status_code.map(|s| s >= 400).unwrap_or(true) || req.error_text.is_some()
        });
    }
    if output.requests.len() > limit {
        let start = output.requests.len() - limit;
        output.requests.drain(..start);
        output.truncated = true;
    }
    for record in &mut output.requests {
        record.url = redact_sensitive_url(&record.url);
        if let Some(ref err) = record.error_text {
            record.error_text = Some(redact_inline_credentials(err));
        }
    }
    output
}

/// Sanitizes and bounds merged console errors/exceptions and failed network requests for
/// `prism_read_console_and_errors`, ensuring Cookie/Authorization headers, URL userinfo, and
/// sensitive query tokens are never exposed over MCP.
pub fn sanitize_console_and_errors_output(
    mut output: ReadConsoleAndErrorsOutput,
    include_warnings: bool,
    limit: usize,
) -> ReadConsoleAndErrorsOutput {
    output.console_errors.retain(|e| {
        let lvl = e.level.trim();
        lvl.eq_ignore_ascii_case("error")
            || lvl.eq_ignore_ascii_case("exception")
            || lvl.eq_ignore_ascii_case("assert")
            || (include_warnings
                && (lvl.eq_ignore_ascii_case("warn") || lvl.eq_ignore_ascii_case("warning")))
    });
    if output.console_errors.len() > limit {
        let start = output.console_errors.len() - limit;
        output.console_errors.drain(..start);
        output.truncated = true;
    }
    for entry in &mut output.console_errors {
        entry.message = redact_inline_credentials(&entry.message);
        if let Some(ref src) = entry.source {
            entry.source = Some(redact_sensitive_url(src));
        }
    }

    output.failed_requests.retain(|req| {
        req.status_code.map(|s| s >= 400).unwrap_or(true) || req.error_text.is_some()
    });
    if output.failed_requests.len() > limit {
        let start = output.failed_requests.len() - limit;
        output.failed_requests.drain(..start);
        output.truncated = true;
    }
    for record in &mut output.failed_requests {
        record.url = redact_sensitive_url(&record.url);
        if let Some(ref err) = record.error_text {
            record.error_text = Some(redact_inline_credentials(err));
        }
    }
    output
}

/// Strips URL userinfo (`user:pass@`) and redacts values of sensitive query parameters.
pub fn redact_sensitive_url(raw_url: &str) -> String {
    let Ok(mut parsed) = Url::parse(raw_url) else {
        return redact_inline_credentials(raw_url);
    };
    let _ = parsed.set_username("");
    let _ = parsed.set_password(None);

    let has_query = parsed.query().is_some();
    if has_query {
        let pairs: Vec<(String, String)> = parsed
            .query_pairs()
            .map(|(k, v)| {
                if is_sensitive_param_key(&k) {
                    (k.into_owned(), "REDACTED".to_owned())
                } else {
                    (k.into_owned(), v.into_owned())
                }
            })
            .collect();
        let mut ser = parsed.query_pairs_mut();
        ser.clear();
        for (k, v) in pairs {
            ser.append_pair(&k, &v);
        }
    }
    parsed.into()
}

fn is_sensitive_param_key(key: &str) -> bool {
    let lower = key.to_ascii_lowercase();
    matches!(
        lower.as_str(),
        "token"
            | "access_token"
            | "id_token"
            | "refresh_token"
            | "api_key"
            | "apikey"
            | "key"
            | "secret"
            | "client_secret"
            | "password"
            | "passwd"
            | "pwd"
            | "auth"
            | "authorization"
            | "bearer"
            | "cookie"
            | "session"
            | "session_id"
            | "sessionid"
            | "sid"
            | "jwt"
            | "code"
            | "sig"
            | "signature"
            | "x-api-key"
    ) || lower.contains("token")
        || lower.contains("secret")
        || lower.contains("password")
        || lower.contains("cookie")
        || lower.contains("apikey")
        || lower.contains("api_key")
}

/// Redacts all ASCII case-insensitive occurrences of `Authorization:`, `Cookie:`, `Set-Cookie:`,
/// and `Bearer <token>` credentials from log/error/DOM strings without re-matching redacted text.
pub fn redact_inline_credentials(raw: &str) -> String {
    let header_redacted = redact_header_lines_case_insensitive(raw);
    redact_bearer_tokens_case_insensitive(&header_redacted)
}

fn redact_header_lines_case_insensitive(raw: &str) -> String {
    const HEADERS: [&str; 3] = ["authorization:", "set-cookie:", "cookie:"];
    let bytes = raw.as_bytes();
    let mut out = String::with_capacity(raw.len());
    let mut i = 0usize;

    while i < bytes.len() {
        let matched = HEADERS.iter().find(|&&hdr| {
            let hlen = hdr.len();
            i + hlen <= bytes.len() && bytes[i..i + hlen].eq_ignore_ascii_case(hdr.as_bytes())
        });

        if let Some(&hdr) = matched {
            let hlen = hdr.len();
            out.push_str(&raw[i..i + hlen]);
            out.push_str(" [REDACTED]");
            let mut end = i + hlen;
            while end < bytes.len() && bytes[end] != b'\r' && bytes[end] != b'\n' {
                end += 1;
            }
            i = end;
            continue;
        }

        let ch = raw[i..].chars().next().expect("valid UTF-8 boundary");
        out.push(ch);
        i += ch.len_utf8();
    }

    out
}

fn redact_bearer_tokens_case_insensitive(raw: &str) -> String {
    const PREFIX: &[u8] = b"bearer ";
    let bytes = raw.as_bytes();
    let mut out = String::with_capacity(raw.len());
    let mut i = 0usize;

    while i < bytes.len() {
        if i + PREFIX.len() <= bytes.len()
            && bytes[i..i + PREFIX.len()].eq_ignore_ascii_case(PREFIX)
        {
            out.push_str(&raw[i..i + PREFIX.len()]);
            let mut tok_start = i + PREFIX.len();
            while tok_start < bytes.len() && (bytes[tok_start] == b' ' || bytes[tok_start] == b'\t')
            {
                tok_start += 1;
            }
            let mut tok_end = tok_start;
            while tok_end < bytes.len() {
                let ch = raw[tok_end..].chars().next().expect("valid UTF-8 boundary");
                if ch.is_whitespace() || matches!(ch, '"' | '\'' | ';' | ',' | ')' | ']' | '}') {
                    break;
                }
                tok_end += ch.len_utf8();
            }
            if tok_end > tok_start {
                out.push_str("[REDACTED]");
                i = tok_end;
            } else {
                i = tok_start;
            }
            continue;
        }

        let ch = raw[i..].chars().next().expect("valid UTF-8 boundary");
        out.push(ch);
        i += ch.len_utf8();
    }

    out
}

// ============================================================================
// Zero-Code Web-to-MCP Custom DSL Tool Registry
// ============================================================================

/// Scalar JSON Schema type permitted for a custom Web-to-MCP tool parameter.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum CustomToolParamType {
    #[default]
    String,
    Integer,
    Number,
    Boolean,
}

impl CustomToolParamType {
    pub const fn json_schema_type(self) -> &'static str {
        match self {
            Self::String => "string",
            Self::Integer => "integer",
            Self::Number => "number",
            Self::Boolean => "boolean",
        }
    }
}

/// Parameter metadata for a recorded Zero-Code Web-to-MCP tool.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CustomToolParameterSpec {
    pub name: String,
    #[serde(default, rename = "type", alias = "param_type", alias = "paramType")]
    pub param_type: CustomToolParamType,
    #[serde(default)]
    pub description: String,
    #[serde(default = "default_true")]
    pub required: bool,
    #[serde(default, alias = "defaultValue", alias = "default_value")]
    pub default_value: Option<String>,
}

/// Recorded workflow published as a named MCP tool backed by `prism-dsl`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CustomDslToolSpec {
    pub name: String,
    #[serde(default)]
    pub description: String,
    #[serde(default, alias = "targetOrigin", alias = "target_origin")]
    pub target_origin: Option<String>,
    #[serde(default, alias = "allowedOrigins")]
    pub allowed_origins: Vec<String>,
    #[serde(alias = "dslTemplate")]
    pub dsl_template: String,
    #[serde(default = "default_custom_max_steps", alias = "maxSteps")]
    pub max_steps: u8,
    #[serde(default)]
    pub parameters: Vec<CustomToolParameterSpec>,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default, alias = "createdAt")]
    pub created_at: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(untagged)]
enum CustomToolsFileFormat {
    Envelope {
        #[serde(default)]
        #[allow(dead_code)]
        version: Option<u32>,
        tools: Vec<CustomDslToolSpec>,
    },
    List(Vec<CustomDslToolSpec>),
}

/// Errors raised while loading or validating custom Web-to-MCP DSL tool specs.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum CustomToolRegistryError {
    #[error("I/O error reading custom tools file '{path}': {message}")]
    Io { path: String, message: String },
    #[error("refusing to load custom tools file '{path}': {reason}")]
    InsecureFile { path: String, reason: String },
    #[error("invalid custom tools JSON: {0}")]
    InvalidJson(String),
    #[error("invalid custom tool specification '{name}': {reason}")]
    InvalidSpec { name: String, reason: String },
}

/// Validates a custom Web-to-MCP tool name against strict allowlist and security rules:
/// - Matches `^[a-z][a-z0-9_]{2,48}$` (3 to 49 ASCII chars)
/// - Never collides with core 6 tools or built-in 5 extension tools
/// - Never resembles a security-policy mutation tool
pub fn is_valid_custom_tool_name(name: &str) -> bool {
    let bytes = name.as_bytes();
    if !(3..=49).contains(&bytes.len()) {
        return false;
    }
    if !bytes[0].is_ascii_lowercase() {
        return false;
    }
    if !bytes
        .iter()
        .all(|&b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
    {
        return false;
    }
    if ALLOWED_TOOL_NAMES.contains(&name) || EXTENSION_TOOL_NAMES.contains(&name) {
        return false;
    }
    if is_forbidden_security_tool_name(name) {
        return false;
    }
    let lower = name.to_ascii_lowercase();
    if lower.contains("security")
        || lower.contains("policy")
        || lower.contains("zero_ai")
        || lower.contains("audit_log")
    {
        return false;
    }
    true
}

impl CustomDslToolSpec {
    /// Statically validates tool name, step cap, parameter names, and placeholder safety.
    pub fn validate(&self) -> Result<(), CustomToolRegistryError> {
        if !is_valid_custom_tool_name(&self.name) {
            return Err(CustomToolRegistryError::InvalidSpec {
                name: self.name.clone(),
                reason: "tool name must match ^[a-z][a-z0-9_]{2,48}$ and must not collide with built-in or security-policy tool names"
                    .to_owned(),
            });
        }

        if self.dsl_template.trim().is_empty() {
            return Err(CustomToolRegistryError::InvalidSpec {
                name: self.name.clone(),
                reason: "dsl_template must not be empty".to_owned(),
            });
        }

        if !(MIN_DSL_MAX_STEPS..=MAX_DSL_MAX_STEPS).contains(&self.max_steps) {
            return Err(CustomToolRegistryError::InvalidSpec {
                name: self.name.clone(),
                reason: format!(
                    "max_steps must be between {MIN_DSL_MAX_STEPS} and {MAX_DSL_MAX_STEPS}, got {}",
                    self.max_steps
                ),
            });
        }

        let mut declared_params = HashSet::new();
        for param in &self.parameters {
            if !is_valid_param_name(&param.name) {
                return Err(CustomToolRegistryError::InvalidSpec {
                    name: self.name.clone(),
                    reason: format!(
                        "invalid parameter name '{}': expected ^[a-zA-Z][a-zA-Z0-9_]{{0,31}}$",
                        param.name
                    ),
                });
            }
            if !declared_params.insert(param.name.as_str()) {
                return Err(CustomToolRegistryError::InvalidSpec {
                    name: self.name.clone(),
                    reason: format!("duplicate parameter name '{}'", param.name),
                });
            }
        }

        let placeholders =
            extract_and_verify_quoted_placeholders(&self.dsl_template).map_err(|reason| {
                CustomToolRegistryError::InvalidSpec {
                    name: self.name.clone(),
                    reason,
                }
            })?;

        for placeholder in placeholders {
            if !declared_params.contains(placeholder.as_str()) {
                return Err(CustomToolRegistryError::InvalidSpec {
                    name: self.name.clone(),
                    reason: format!(
                        "placeholder '{{{{{placeholder}}}}}' in dsl_template is not declared in parameters"
                    ),
                });
            }
        }

        Ok(())
    }

    /// Converts this custom tool specification into an MCP `tools/list` [`McpToolDefinition`].
    pub fn to_tool_definition(&self) -> McpToolDefinition {
        let mut properties = Map::new();
        let mut required = Vec::new();

        for param in &self.parameters {
            let mut prop = Map::new();
            prop.insert(
                "type".to_owned(),
                Value::String(param.param_type.json_schema_type().to_owned()),
            );
            if !param.description.trim().is_empty() {
                prop.insert(
                    "description".to_owned(),
                    Value::String(param.description.clone()),
                );
            }
            if let Some(ref def) = param.default_value {
                prop.insert("default".to_owned(), Value::String(def.clone()));
            }
            properties.insert(param.name.clone(), Value::Object(prop));
            if param.required && param.default_value.is_none() {
                required.push(Value::String(param.name.clone()));
            }
        }

        let mut schema = json!({
            "type": "object",
            "additionalProperties": false,
            "properties": Value::Object(properties),
        });
        if !required.is_empty() {
            if let Some(obj) = schema.as_object_mut() {
                obj.insert("required".to_owned(), Value::Array(required));
            }
        }

        let description = if self.description.trim().is_empty() {
            format!("Custom Prism DSL workflow tool '{}'.", self.name)
        } else {
            self.description.clone()
        };

        let effective_origins: Vec<String> = if !self.allowed_origins.is_empty() {
            self.allowed_origins.clone()
        } else if let Some(ref origin) = self.target_origin {
            vec![origin.clone()]
        } else {
            Vec::new()
        };

        McpToolDefinition {
            name: self.name.clone(),
            description,
            input_schema: schema,
            output_schema: None,
            annotations: Some(json!({
                "riskTier": "yellow",
                "customWorkflow": true,
                "readOnlyHint": false,
                "destructiveHint": false,
                "idempotentHint": false,
                "openWorldHint": true,
                "targetOrigin": self.target_origin,
                "allowedOrigins": effective_origins,
                "maxSteps": self.max_steps,
            })),
        }
    }

    /// Validates caller arguments (`additionalProperties: false`) and renders a safe `prism-dsl`
    /// script with every parameter escaped for `prism-dsl`'s double-quoted string grammar.
    pub fn render_dsl(&self, arguments: Option<&Value>) -> Result<RunDslInput, ValidationError> {
        let empty = Map::new();
        let obj = match arguments {
            None => &empty,
            Some(Value::Object(map)) => map,
            Some(_) => {
                return Err(ValidationError(
                    "tool 'arguments' must be a JSON object".to_owned(),
                ));
            }
        };

        let allowed_names: HashSet<&str> =
            self.parameters.iter().map(|p| p.name.as_str()).collect();
        for key in obj.keys() {
            if !allowed_names.contains(key.as_str()) {
                return Err(ValidationError(format!(
                    "unknown parameter '{key}' for custom tool '{}' (additionalProperties: false)",
                    self.name
                )));
            }
        }

        let mut escaped_values: HashMap<String, String> =
            HashMap::with_capacity(self.parameters.len());
        for param in &self.parameters {
            let raw_str = match obj.get(&param.name) {
                Some(val) => coerce_typed_param(param, val)?,
                None => match &param.default_value {
                    Some(def) => def.clone(),
                    None if !param.required => String::new(),
                    None => {
                        return Err(ValidationError(format!(
                            "missing required parameter '{}' for custom tool '{}'",
                            param.name, self.name
                        )));
                    }
                },
            };

            let escaped = escape_dsl_string_param(&raw_str, &param.name)?;
            escaped_values.insert(param.name.clone(), escaped);
        }

        let rendered = substitute_template_placeholders(&self.dsl_template, &escaped_values);
        Ok(RunDslInput {
            dsl_source: rendered,
            max_steps: self.max_steps,
        })
    }
}

/// Thread-safe registry of Zero-Code Web-to-MCP custom DSL tools with optional disk hot-reload.
#[derive(Debug)]
pub struct CustomToolRegistry {
    source_path: Option<PathBuf>,
    state: RwLock<RegistryState>,
}

#[derive(Debug, Default)]
struct RegistryState {
    tools: HashMap<String, CustomDslToolSpec>,
    ordered_names: Vec<String>,
    last_modified: Option<SystemTime>,
}

impl Default for CustomToolRegistry {
    fn default() -> Self {
        Self::new()
    }
}

impl CustomToolRegistry {
    /// Creates an empty in-memory custom tool registry.
    pub fn new() -> Self {
        Self {
            source_path: None,
            state: RwLock::new(RegistryState::default()),
        }
    }

    /// Creates a registry backed by a JSON file on disk (e.g. `~/.prism/custom_mcp_tools.json`).
    ///
    /// If the file does not exist yet, starts empty and automatically loads once created.
    pub fn from_file_optional(path: impl Into<PathBuf>) -> Result<Self, CustomToolRegistryError> {
        let path = path.into();
        let registry = Self {
            source_path: Some(path.clone()),
            state: RwLock::new(RegistryState::default()),
        };
        if path.exists() {
            registry.reload_from_disk()?;
        }
        Ok(registry)
    }

    /// Returns the default shared Web-to-MCP custom tools file path (`~/.prism/custom_mcp_tools.json`).
    pub fn default_tools_file_path() -> Option<PathBuf> {
        std::env::var_os("HOME")
            .filter(|h| !h.is_empty())
            .map(|home| {
                PathBuf::from(home)
                    .join(".prism")
                    .join("custom_mcp_tools.json")
            })
    }

    /// Registers a validated custom DSL tool directly in memory.
    pub fn register(&self, spec: CustomDslToolSpec) -> Result<(), CustomToolRegistryError> {
        spec.validate()?;
        let mut guard = self
            .state
            .write()
            .map_err(|_| CustomToolRegistryError::InvalidSpec {
                name: spec.name.clone(),
                reason: "custom tool registry lock poisoned".to_owned(),
            })?;

        if !guard.tools.contains_key(&spec.name) && guard.tools.len() >= MAX_CUSTOM_TOOLS_COUNT {
            return Err(CustomToolRegistryError::InvalidSpec {
                name: spec.name,
                reason: format!("maximum custom tools limit ({MAX_CUSTOM_TOOLS_COUNT}) reached"),
            });
        }

        if !guard.tools.contains_key(&spec.name) {
            guard.ordered_names.push(spec.name.clone());
        }
        guard.tools.insert(spec.name.clone(), spec);
        Ok(())
    }

    /// Unregisters a custom tool by name.
    pub fn unregister(&self, name: &str) -> bool {
        if let Ok(mut guard) = self.state.write() {
            if guard.tools.remove(name).is_some() {
                guard.ordered_names.retain(|n| n != name);
                return true;
            }
        }
        false
    }

    /// Reloads the backing JSON file from disk if present and modified.
    pub fn reload_if_changed(&self) -> Result<(), CustomToolRegistryError> {
        let Some(ref path) = self.source_path else {
            return Ok(());
        };
        let meta = match fs::symlink_metadata(path) {
            Ok(m) => m,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(err) => {
                return Err(CustomToolRegistryError::Io {
                    path: path.display().to_string(),
                    message: err.to_string(),
                });
            }
        };
        let modified = meta.modified().ok();
        let unchanged = self
            .state
            .read()
            .map(|g| g.last_modified.is_some() && g.last_modified == modified)
            .unwrap_or(false);
        if unchanged {
            return Ok(());
        }
        self.reload_from_disk()
    }

    /// Unconditionally loads and validates custom tools from `source_path`.
    pub fn reload_from_disk(&self) -> Result<(), CustomToolRegistryError> {
        let Some(ref path) = self.source_path else {
            return Ok(());
        };
        let (specs, modified) = load_custom_tools_file(path)?;
        let mut guard = self.state.write().map_err(|_| {
            CustomToolRegistryError::InvalidJson("custom tool registry lock poisoned".to_owned())
        })?;
        guard.tools.clear();
        guard.ordered_names.clear();
        for spec in specs {
            guard.ordered_names.push(spec.name.clone());
            guard.tools.insert(spec.name.clone(), spec);
        }
        guard.last_modified = modified;
        Ok(())
    }

    /// Returns MCP tool definitions for all enabled custom tools.
    pub fn tool_definitions(&self) -> Vec<McpToolDefinition> {
        self.state
            .read()
            .map(|guard| {
                guard
                    .ordered_names
                    .iter()
                    .filter_map(|name| guard.tools.get(name))
                    .filter(|spec| spec.enabled)
                    .map(CustomDslToolSpec::to_tool_definition)
                    .collect()
            })
            .unwrap_or_default()
    }

    /// Looks up an enabled custom tool by name.
    pub fn get(&self, name: &str) -> Option<CustomDslToolSpec> {
        self.state
            .read()
            .ok()
            .and_then(|guard| guard.tools.get(name).filter(|s| s.enabled).cloned())
    }
}

fn load_custom_tools_file(
    path: &Path,
) -> Result<(Vec<CustomDslToolSpec>, Option<SystemTime>), CustomToolRegistryError> {
    let pre_meta = fs::symlink_metadata(path).map_err(|err| CustomToolRegistryError::Io {
        path: path.display().to_string(),
        message: err.to_string(),
    })?;
    if pre_meta.file_type().is_symlink() {
        return Err(CustomToolRegistryError::InsecureFile {
            path: path.display().to_string(),
            reason: "symlinks are forbidden".to_owned(),
        });
    }

    let mut opts = OpenOptions::new();
    opts.read(true);
    #[cfg(target_os = "macos")]
    {
        use std::os::unix::fs::OpenOptionsExt;
        // O_NOFOLLOW on macOS closes the stat-to-open symlink TOCTOU window.
        opts.custom_flags(0x0100);
    }

    let mut file = opts.open(path).map_err(|err| CustomToolRegistryError::Io {
        path: path.display().to_string(),
        message: err.to_string(),
    })?;

    let meta = file.metadata().map_err(|err| CustomToolRegistryError::Io {
        path: path.display().to_string(),
        message: err.to_string(),
    })?;
    if !meta.file_type().is_file() {
        return Err(CustomToolRegistryError::InsecureFile {
            path: path.display().to_string(),
            reason: "not a regular file".to_owned(),
        });
    }
    if meta.len() > MAX_CUSTOM_TOOLS_FILE_BYTES {
        return Err(CustomToolRegistryError::InsecureFile {
            path: path.display().to_string(),
            reason: format!("file exceeds maximum size ({MAX_CUSTOM_TOOLS_FILE_BYTES} bytes)"),
        });
    }

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = meta.permissions().mode() & 0o777;
        if mode & 0o022 != 0 {
            return Err(CustomToolRegistryError::InsecureFile {
                path: path.display().to_string(),
                reason: format!(
                    "file permissions {mode:04o} allow group/other write access; require owner-only write (e.g. 0600)"
                ),
            });
        }
    }

    let mut raw = String::new();
    file.by_ref()
        .take(MAX_CUSTOM_TOOLS_FILE_BYTES + 1)
        .read_to_string(&mut raw)
        .map_err(|err| CustomToolRegistryError::Io {
            path: path.display().to_string(),
            message: err.to_string(),
        })?;
    if raw.len() as u64 > MAX_CUSTOM_TOOLS_FILE_BYTES {
        return Err(CustomToolRegistryError::InsecureFile {
            path: path.display().to_string(),
            reason: format!("file exceeds maximum size ({MAX_CUSTOM_TOOLS_FILE_BYTES} bytes)"),
        });
    }

    let parsed: CustomToolsFileFormat = serde_json::from_str(&raw)
        .map_err(|err| CustomToolRegistryError::InvalidJson(err.to_string()))?;

    let specs = match parsed {
        CustomToolsFileFormat::Envelope { tools, .. } | CustomToolsFileFormat::List(tools) => tools,
    };

    if specs.len() > MAX_CUSTOM_TOOLS_COUNT {
        return Err(CustomToolRegistryError::InvalidJson(format!(
            "custom tools count {} exceeds maximum {MAX_CUSTOM_TOOLS_COUNT}",
            specs.len()
        )));
    }

    let mut seen = HashSet::new();
    for spec in &specs {
        spec.validate()?;
        if !seen.insert(spec.name.as_str()) {
            return Err(CustomToolRegistryError::InvalidSpec {
                name: spec.name.clone(),
                reason: "duplicate tool name in custom tools file".to_owned(),
            });
        }
    }

    Ok((specs, meta.modified().ok()))
}

/// Scans `template` in exact lockstep with `crates/prism-dsl/src/lexer.rs` (skipping `//...\n`
/// line comments and nestable `(* ... *)` block comments, forbidding unescaped newlines and
/// invalid escape sequences inside strings) and guarantees every `{{param}}` placeholder occurs
/// ONLY inside a double-quoted DSL string literal (`"..."`).
fn extract_and_verify_quoted_placeholders(template: &str) -> Result<Vec<String>, String> {
    let bytes = template.as_bytes();
    let mut i = 0usize;
    let mut in_string = false;
    let mut block_comment_depth = 0usize;
    let mut placeholders = Vec::new();

    while i < bytes.len() {
        let b = bytes[i];

        if block_comment_depth > 0 {
            if i + 1 < bytes.len() && b == b'(' && bytes[i + 1] == b'*' {
                block_comment_depth += 1;
                i += 2;
            } else if i + 1 < bytes.len() && b == b'*' && bytes[i + 1] == b')' {
                block_comment_depth -= 1;
                i += 2;
            } else {
                i += 1;
            }
            continue;
        }

        if in_string {
            if b == b'\n' || b == b'\r' {
                return Err("unescaped newline in string literal in dsl_template".to_owned());
            }
            if b == b'\\' {
                if i + 1 >= bytes.len() {
                    return Err("unterminated escape sequence in dsl_template".to_owned());
                }
                let escaped = bytes[i + 1];
                if !matches!(escaped, b'"' | b'\\' | b'n' | b'r' | b't') {
                    return Err(format!(
                        "invalid escape sequence '\\{}' in dsl_template",
                        escaped as char
                    ));
                }
                i += 2;
                continue;
            }
            if b == b'"' {
                in_string = false;
                i += 1;
                continue;
            }
            if i + 1 < bytes.len() && b == b'{' && bytes[i + 1] == b'{' {
                let start = i + 2;
                let Some(rel_end) = template[start..].find("}}") else {
                    return Err("unclosed '{{' placeholder inside dsl_template".to_owned());
                };
                let name = &template[start..start + rel_end];
                if !is_valid_param_name(name) {
                    return Err(format!(
                        "invalid placeholder name '{{{{{name}}}}}' in dsl_template"
                    ));
                }
                placeholders.push(name.to_owned());
                i = start + rel_end + 2;
                continue;
            }
            i += 1;
        } else {
            if i + 1 < bytes.len() && b == b'/' && bytes[i + 1] == b'/' {
                i += 2;
                while i < bytes.len() && bytes[i] != b'\n' {
                    i += 1;
                }
                continue;
            }
            if i + 1 < bytes.len() && b == b'(' && bytes[i + 1] == b'*' {
                block_comment_depth = 1;
                i += 2;
                continue;
            }
            if b == b'"' {
                in_string = true;
                i += 1;
                continue;
            }
            if i + 1 < bytes.len() && b == b'{' && bytes[i + 1] == b'{' {
                return Err(
                    "placeholders '{{param}}' must appear strictly inside double-quoted DSL string literals"
                        .to_owned(),
                );
            }
            i += 1;
        }
    }

    if block_comment_depth > 0 {
        return Err("unterminated block comment in dsl_template".to_owned());
    }
    if in_string {
        return Err("unterminated string literal in dsl_template".to_owned());
    }

    Ok(placeholders)
}

/// Escapes a parameter string for safe embedding inside a `prism-dsl` double-quoted string literal.
///
/// Rejects NUL and other non-whitespace control characters and escapes `\\`, `"`, `\n`, `\r`, `\t`
/// in exact lockstep with `crates/prism-dsl/src/lexer.rs`.
pub fn escape_dsl_string_param(raw: &str, param_name: &str) -> Result<String, ValidationError> {
    if raw.len() > MAX_CUSTOM_PARAM_VALUE_BYTES {
        return Err(ValidationError(format!(
            "parameter '{param_name}' exceeds maximum length ({MAX_CUSTOM_PARAM_VALUE_BYTES} bytes)"
        )));
    }

    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if c.is_control() => {
                return Err(ValidationError(format!(
                    "parameter '{param_name}' contains disallowed control character U+{:04X}",
                    c as u32
                )));
            }
            other => out.push(other),
        }
    }
    Ok(out)
}

fn substitute_template_placeholders(
    template: &str,
    escaped_values: &HashMap<String, String>,
) -> String {
    let mut out = String::with_capacity(template.len() + 64);
    let mut rest = template;
    while let Some(open_idx) = rest.find("{{") {
        out.push_str(&rest[..open_idx]);
        let after_open = &rest[open_idx + 2..];
        if let Some(close_idx) = after_open.find("}}") {
            let name = &after_open[..close_idx];
            if let Some(val) = escaped_values.get(name) {
                out.push_str(val);
            } else {
                out.push_str("{{");
                out.push_str(name);
                out.push_str("}}");
            }
            rest = &after_open[close_idx + 2..];
        } else {
            out.push_str(&rest[open_idx..]);
            rest = "";
        }
    }
    out.push_str(rest);
    out
}

fn coerce_typed_param(
    param: &CustomToolParameterSpec,
    value: &Value,
) -> Result<String, ValidationError> {
    match param.param_type {
        CustomToolParamType::String => value
            .as_str()
            .map(str::to_owned)
            .ok_or_else(|| ValidationError(format!("parameter '{}' must be a string", param.name))),
        CustomToolParamType::Integer => {
            if let Some(n) = value.as_i64() {
                Ok(n.to_string())
            } else if let Some(n) = value.as_u64() {
                Ok(n.to_string())
            } else {
                Err(ValidationError(format!(
                    "parameter '{}' must be an integer",
                    param.name
                )))
            }
        }
        CustomToolParamType::Number => value
            .as_f64()
            .filter(|f| f.is_finite())
            .map(|f| f.to_string())
            .ok_or_else(|| {
                ValidationError(format!(
                    "parameter '{}' must be a finite number",
                    param.name
                ))
            }),
        CustomToolParamType::Boolean => value.as_bool().map(|b| b.to_string()).ok_or_else(|| {
            ValidationError(format!("parameter '{}' must be a boolean", param.name))
        }),
    }
}

fn is_valid_param_name(name: &str) -> bool {
    let bytes = name.as_bytes();
    if bytes.is_empty() || bytes.len() > 32 {
        return false;
    }
    if !bytes[0].is_ascii_alphabetic() {
        return false;
    }
    bytes
        .iter()
        .all(|&b| b.is_ascii_alphanumeric() || b == b'_')
}

fn validate_selector(selector: &str) -> Result<(), ValidationError> {
    let trimmed = selector.trim();
    if trimmed.is_empty() || trimmed.len() > MAX_CSS_SELECTOR_BYTES {
        return Err(ValidationError(format!(
            "parameter 'selector' must be between 1 and {MAX_CSS_SELECTOR_BYTES} bytes"
        )));
    }
    if trimmed.chars().any(char::is_control) {
        return Err(ValidationError(
            "parameter 'selector' must not contain control characters".to_owned(),
        ));
    }
    Ok(())
}

fn reject_unknown_fields(
    obj: &Map<String, Value>,
    allowed: &[&str],
) -> Result<(), ValidationError> {
    for key in obj.keys() {
        if !allowed.contains(&key.as_str()) {
            return Err(ValidationError(format!(
                "unknown parameter '{key}' (additionalProperties: false)"
            )));
        }
    }
    Ok(())
}

fn require_non_empty_string(
    obj: &Map<String, Value>,
    field: &str,
) -> Result<String, ValidationError> {
    let val = obj
        .get(field)
        .ok_or_else(|| ValidationError(format!("missing required parameter '{field}'")))?;
    let s = val
        .as_str()
        .ok_or_else(|| ValidationError(format!("parameter '{field}' must be a string")))?;
    if s.trim().is_empty() {
        return Err(ValidationError(format!(
            "parameter '{field}' must not be empty"
        )));
    }
    Ok(s.to_owned())
}

fn parse_exact_integer(value: &Value, field: &str) -> Result<i128, ValidationError> {
    if let Some(n) = value.as_i64() {
        return Ok(i128::from(n));
    }
    if let Some(n) = value.as_u64() {
        return Ok(i128::from(n));
    }
    Err(ValidationError(format!(
        "parameter '{field}' must be an integer"
    )))
}

fn parse_required_u64_min(
    obj: &Map<String, Value>,
    field: &str,
    min: u64,
) -> Result<u64, ValidationError> {
    let val = obj
        .get(field)
        .ok_or_else(|| ValidationError(format!("missing required parameter '{field}'")))?;
    let parsed = parse_exact_integer(val, field)?;
    if parsed < i128::from(min) || parsed > i128::from(u64::MAX) {
        return Err(ValidationError(format!(
            "parameter '{field}' must be an integer >= {min}, got {parsed}"
        )));
    }
    Ok(parsed as u64)
}

fn parse_optional_wait_matcher(
    obj: &Map<String, Value>,
    field: &str,
) -> Result<Option<String>, ValidationError> {
    let Some(val) = obj.get(field) else {
        return Ok(None);
    };
    let s = val
        .as_str()
        .ok_or_else(|| ValidationError(format!("parameter '{field}' must be a string")))?;
    if s.trim().is_empty()
        || s.len() > MAX_WAIT_CONDITION_TEXT_BYTES
        || s.chars().any(char::is_control)
    {
        return Err(ValidationError(format!(
            "parameter '{field}' must be a non-empty string (<= {MAX_WAIT_CONDITION_TEXT_BYTES} bytes, no control chars)"
        )));
    }
    Ok(Some(s.to_owned()))
}

fn parse_bounded_usize(
    raw: Option<&Value>,
    field: &str,
    min: usize,
    max: usize,
    default: usize,
) -> Result<usize, ValidationError> {
    let Some(val) = raw else {
        return Ok(default);
    };
    let parsed = if let Some(n) = val.as_i64() {
        i128::from(n)
    } else if let Some(n) = val.as_u64() {
        i128::from(n)
    } else {
        return Err(ValidationError(format!(
            "parameter '{field}' must be an integer"
        )));
    };
    if !(min as i128..=max as i128).contains(&parsed) {
        return Err(ValidationError(format!(
            "parameter '{field}' must be between {min} and {max}, got {parsed}"
        )));
    }
    Ok(parsed as usize)
}

const fn default_true() -> bool {
    true
}

const fn default_custom_max_steps() -> u8 {
    DEFAULT_DSL_MAX_STEPS
}
