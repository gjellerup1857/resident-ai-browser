use serde::{Deserialize, Serialize};
use thiserror::Error;

/// 原始碼中的 1-indexed 位置資訊（行號與欄號皆以字元計數）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Span {
    pub line: usize,
    pub col: usize,
}

impl Span {
    pub const fn new(line: usize, col: usize) -> Self {
        Self { line, col }
    }
}

/// 詞法分析、語法解析與靜態安全驗證階段的錯誤型別。
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum DslError {
    #[error("DSL source exceeds maximum allowed size ({size} bytes > {max} bytes)")]
    SourceTooLarge { size: usize, max: usize },

    #[error("unterminated block comment starting at line {line}, col {col}")]
    UnterminatedComment { line: usize, col: usize },

    #[error("unterminated string literal starting at line {line}, col {col}")]
    UnterminatedString { line: usize, col: usize },

    #[error("unescaped newline in string literal at line {line}, col {col}")]
    UnescapedNewlineInString { line: usize, col: usize },

    #[error("invalid escape sequence '\\{escape}' in string literal at line {line}, col {col}")]
    InvalidEscapeSequence {
        escape: char,
        line: usize,
        col: usize,
    },

    #[error("unexpected character '{ch}' at line {line}, col {col}")]
    UnexpectedChar { ch: char, line: usize, col: usize },

    #[error("invalid node id at line {line}, col {col}: expected digits immediately after '#'")]
    InvalidNodeIdSyntax { line: usize, col: usize },

    #[error("invalid target alias '@{alias}' at line {line}, col {col}: expected '@active_tab' or '@sidepanel'")]
    InvalidTargetAlias {
        alias: String,
        line: usize,
        col: usize,
    },

    #[error("integer literal '{raw}' overflows allowed range at line {line}, col {col}")]
    IntegerOverflow {
        raw: String,
        line: usize,
        col: usize,
    },

    #[error("unexpected token at line {line}, col {col}: expected {expected}, found {found}")]
    UnexpectedToken {
        expected: String,
        found: String,
        line: usize,
        col: usize,
    },

    #[error("unbounded loop keyword '{keyword}' is forbidden at line {line}, col {col}; only bounded 'repeat 1..=5' is allowed")]
    UnboundedLoopForbidden {
        keyword: String,
        line: usize,
        col: usize,
    },

    #[error("nested 'repeat' block is forbidden at line {line}, col {col}")]
    NestedRepeatForbidden { line: usize, col: usize },

    #[error("statement '{found}' is not allowed inside 'repeat' block at line {line}, col {col}; only action and wait statements are permitted")]
    InvalidRepeatStatement {
        found: String,
        line: usize,
        col: usize,
    },

    #[error(
        "repeat count {count} at line {line}, col {col} is out of allowed range {min}..={max}"
    )]
    RepeatOutOfRange {
        count: u32,
        min: u32,
        max: u32,
        line: usize,
        col: usize,
    },

    #[error("invalid max_steps value {value} (must be within {min}..={max})")]
    InvalidMaxSteps { value: u32, min: u32, max: u32 },

    #[error("flattened step count {total_steps} exceeds effective step budget {max_steps}")]
    StepBudgetExceeded {
        total_steps: usize,
        max_steps: usize,
    },

    #[error("invalid node id #{node_id} at line {line}, col {col}: node_id must be >= 1")]
    InvalidNodeId {
        node_id: u32,
        line: usize,
        col: usize,
    },

    #[error("invalid allowed origin '{origin}' in policy at line {line}, col {col}: {reason}")]
    InvalidAllowedOrigin {
        origin: String,
        reason: String,
        line: usize,
        col: usize,
    },

    #[error("invalid navigate URL '{url}' at line {line}, col {col}: {reason}")]
    InvalidNavigateUrl {
        url: String,
        reason: String,
        line: usize,
        col: usize,
    },

    #[error("disallowed URL scheme '{scheme}' in navigate URL '{url}' at line {line}, col {col}; only http and https are allowed")]
    DisallowedScheme {
        scheme: String,
        url: String,
        line: usize,
        col: usize,
    },

    #[error("userinfo ('@') is forbidden in URL '{url}' at line {line}, col {col}")]
    UserInfoForbidden {
        url: String,
        line: usize,
        col: usize,
    },

    #[error("navigate URL '{url}' (origin '{actual_origin}') at line {line}, col {col} is not in policy allow_origins")]
    NavigateOriginNotAllowed {
        url: String,
        actual_origin: String,
        line: usize,
        col: usize,
    },

    #[error("wait duration {duration_ms}ms at line {line}, col {col} exceeds single-step limit {max_ms}ms")]
    WaitDurationExceeded {
        duration_ms: u64,
        max_ms: u64,
        line: usize,
        col: usize,
    },

    #[error("total wait duration {total_wait_ms}ms exceeds script limit {max_total_ms}ms")]
    TotalWaitDurationExceeded {
        total_wait_ms: u64,
        max_total_ms: u64,
    },
}

/// 執行期由 `prism-guard` 觸發的阻擋原因，供上層對應標準錯誤碼。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum GuardBlockReason {
    ZeroAiDomain,
    UserRejectedRedAction,
    TaintCrossOrigin,
    SidePanelAiDisabled,
}

/// 沙盒直譯器執行階段的錯誤型別。
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum DslExecError {
    #[error("DSL execution cancelled at step {step_index}")]
    Cancelled { step_index: usize },

    #[error("DSL execution aborted after {consecutive_noops} consecutive no-op actions (threshold: {threshold}) at step {step_index}")]
    RepeatedNoopAbort {
        consecutive_noops: usize,
        threshold: usize,
        step_index: usize,
    },

    #[error("execution step budget {max_steps} exceeded at step {step_index}")]
    StepBudgetExceeded { step_index: usize, max_steps: usize },

    #[error("security guard blocked step ({reason:?}): {detail}")]
    GuardBlocked {
        reason: GuardBlockReason,
        detail: String,
    },

    #[error("stale AXTree revision: {detail}")]
    StaleAxTreeRev { detail: String },

    #[error("browser target not found: {target}")]
    TargetNotFound { target: String },

    #[error("runtime execution error: {message}")]
    RuntimeFailure { message: String },
}
