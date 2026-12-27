//! Standardized MCP error codes and JSON-RPC 2.0 error mappings.
//!
//! Error code identifiers strictly match `contracts/mcp/prism-mcp.schema.json`.

use serde::{Deserialize, Serialize};
use thiserror::Error;

/// Standard JSON-RPC 2.0 error codes.
pub mod jsonrpc_code {
    pub const PARSE_ERROR: i32 = -32700;
    pub const INVALID_REQUEST: i32 = -32600;
    pub const METHOD_NOT_FOUND: i32 = -32601;
    pub const INVALID_PARAMS: i32 = -32602;
    pub const INTERNAL_ERROR: i32 = -32603;
}

/// The 5 contract-mandated MCP business error codes from `contracts/mcp/prism-mcp.schema.json`,
/// plus auxiliary backend error codes for non-contract runtime failures.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum McpErrorCode {
    #[serde(rename = "ERR_ZERO_AI_DOMAIN")]
    ErrZeroAiDomain,
    #[serde(rename = "ERR_USER_REJECTED_RED_ACTION")]
    ErrUserRejectedRedAction,
    #[serde(rename = "ERR_STALE_AXTREE_REV")]
    ErrStaleAxTreeRev,
    #[serde(rename = "ERR_TAINT_CROSS_ORIGIN")]
    ErrTaintCrossOrigin,
    #[serde(rename = "ERR_SIDEPANEL_AI_DISABLED")]
    ErrSidePanelAiDisabled,
    #[serde(rename = "ERR_TARGET_NOT_FOUND")]
    ErrTargetNotFound,
    #[serde(rename = "ERR_DSL_STATIC_CHECK_FAILED")]
    ErrDslStaticCheckFailed,
    #[serde(rename = "ERR_STEP_BUDGET_EXCEEDED")]
    ErrStepBudgetExceeded,
    #[serde(rename = "ERR_INTERNAL")]
    ErrInternal,
}

impl McpErrorCode {
    /// Returns the exact canonical string identifier defined in the contract.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::ErrZeroAiDomain => "ERR_ZERO_AI_DOMAIN",
            Self::ErrUserRejectedRedAction => "ERR_USER_REJECTED_RED_ACTION",
            Self::ErrStaleAxTreeRev => "ERR_STALE_AXTREE_REV",
            Self::ErrTaintCrossOrigin => "ERR_TAINT_CROSS_ORIGIN",
            Self::ErrSidePanelAiDisabled => "ERR_SIDEPANEL_AI_DISABLED",
            Self::ErrTargetNotFound => "ERR_TARGET_NOT_FOUND",
            Self::ErrDslStaticCheckFailed => "ERR_DSL_STATIC_CHECK_FAILED",
            Self::ErrStepBudgetExceeded => "ERR_STEP_BUDGET_EXCEEDED",
            Self::ErrInternal => "ERR_INTERNAL",
        }
    }

    /// Returns the canonical contract description for each error code.
    pub const fn default_message(self) -> &'static str {
        match self {
            Self::ErrZeroAiDomain => {
                "Target matches a built-in or user-configured Zero-AI sensitive domain (banking, medical, auth). Hard-blocked with zero bytes read."
            }
            Self::ErrUserRejectedRedAction => {
                "A Red-tier action was rejected or timed out in the unforgeable native macOS AppKit NSPanel."
            }
            Self::ErrStaleAxTreeRev => {
                "The DOM mutated since the provided axtree_rev. Client must call prism_read_page(mode='axtree') again before acting."
            }
            Self::ErrTaintCrossOrigin => {
                "Detected untrusted cross-origin or cross-pane (main tab <-> @sidepanel) sensitive data flow requiring explicit approval."
            }
            Self::ErrSidePanelAiDisabled => {
                "User disabled 'Allow AI Read' on the Native Side Panel Rail."
            }
            Self::ErrTargetNotFound => "Requested browser target could not be found.",
            Self::ErrDslStaticCheckFailed => {
                "DSL script failed static safety verification and was not executed."
            }
            Self::ErrStepBudgetExceeded => {
                "Execution halted because the configured step budget was exceeded."
            }
            Self::ErrInternal => "Internal Prism backend error.",
        }
    }
}

impl std::fmt::Display for McpErrorCode {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Domain error returned by [`crate::PrismBackend`] implementations.
///
/// All 5 contract business errors map 1:1 to their canonical `ERR_*` codes in MCP tool error
/// payloads (`isError: true`).
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum McpBackendError {
    #[error("ERR_ZERO_AI_DOMAIN: {0}")]
    ZeroAiDomain(String),

    #[error("ERR_USER_REJECTED_RED_ACTION: {0}")]
    UserRejectedRedAction(String),

    #[error("ERR_STALE_AXTREE_REV: {0}")]
    StaleAxTreeRev(String),

    #[error("ERR_TAINT_CROSS_ORIGIN: {0}")]
    TaintCrossOrigin(String),

    #[error("ERR_SIDEPANEL_AI_DISABLED: {0}")]
    SidePanelAiDisabled(String),

    #[error("ERR_TARGET_NOT_FOUND: {0}")]
    TargetNotFound(String),

    #[error("ERR_DSL_STATIC_CHECK_FAILED: {0}")]
    DslStaticCheckFailed(String),

    #[error("ERR_STEP_BUDGET_EXCEEDED: {0}")]
    StepBudgetExceeded(String),

    #[error("ERR_INTERNAL: {0}")]
    Internal(String),
}

impl McpBackendError {
    /// Convenience constructors that use the canonical contract descriptions when no extra
    /// context is needed.
    pub fn zero_ai_domain(detail: impl Into<String>) -> Self {
        Self::ZeroAiDomain(detail.into())
    }

    pub fn user_rejected_red_action(detail: impl Into<String>) -> Self {
        Self::UserRejectedRedAction(detail.into())
    }

    pub fn stale_axtree_rev(detail: impl Into<String>) -> Self {
        Self::StaleAxTreeRev(detail.into())
    }

    pub fn taint_cross_origin(detail: impl Into<String>) -> Self {
        Self::TaintCrossOrigin(detail.into())
    }

    pub fn sidepanel_ai_disabled(detail: impl Into<String>) -> Self {
        Self::SidePanelAiDisabled(detail.into())
    }

    /// Maps this backend error to its canonical [`McpErrorCode`].
    pub const fn code(&self) -> McpErrorCode {
        match self {
            Self::ZeroAiDomain(_) => McpErrorCode::ErrZeroAiDomain,
            Self::UserRejectedRedAction(_) => McpErrorCode::ErrUserRejectedRedAction,
            Self::StaleAxTreeRev(_) => McpErrorCode::ErrStaleAxTreeRev,
            Self::TaintCrossOrigin(_) => McpErrorCode::ErrTaintCrossOrigin,
            Self::SidePanelAiDisabled(_) => McpErrorCode::ErrSidePanelAiDisabled,
            Self::TargetNotFound(_) => McpErrorCode::ErrTargetNotFound,
            Self::DslStaticCheckFailed(_) => McpErrorCode::ErrDslStaticCheckFailed,
            Self::StepBudgetExceeded(_) => McpErrorCode::ErrStepBudgetExceeded,
            Self::Internal(_) => McpErrorCode::ErrInternal,
        }
    }

    /// Returns the human-readable detail message, falling back to the canonical contract message
    /// if the caller passed an empty string.
    pub fn message(&self) -> &str {
        let raw = match self {
            Self::ZeroAiDomain(msg)
            | Self::UserRejectedRedAction(msg)
            | Self::StaleAxTreeRev(msg)
            | Self::TaintCrossOrigin(msg)
            | Self::SidePanelAiDisabled(msg)
            | Self::TargetNotFound(msg)
            | Self::DslStaticCheckFailed(msg)
            | Self::StepBudgetExceeded(msg)
            | Self::Internal(msg) => msg.as_str(),
        };
        if raw.trim().is_empty() {
            self.code().default_message()
        } else {
            raw
        }
    }

    /// Produces the structured JSON payload embedded in MCP tool error responses.
    pub fn to_tool_error_payload(&self) -> ToolErrorPayload {
        ToolErrorPayload {
            error_code: self.code(),
            message: self.message().to_owned(),
        }
    }
}

/// Structured error payload serialized inside MCP `CallToolResult` when `isError` is `true`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ToolErrorPayload {
    pub error_code: McpErrorCode,
    pub message: String,
}

/// Errors produced when configuring or running the local HTTP transport or bearer token file.
#[derive(Debug, Error)]
pub enum TransportError {
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),

    #[error("token file permission verification failed for {path}: expected 0600, got {actual_mode:04o}")]
    InvalidTokenPermissions { path: String, actual_mode: u32 },

    #[error("invalid bearer token format: {0}")]
    InvalidTokenFormat(String),
}
