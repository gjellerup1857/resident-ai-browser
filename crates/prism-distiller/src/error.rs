use thiserror::Error;

/// Minimum allowed `max_tokens` per `contracts/mcp/prism-mcp.schema.json`.
pub const MIN_MAX_TOKENS: u32 = 256;

/// Maximum allowed `max_tokens` per `contracts/mcp/prism-mcp.schema.json`.
pub const MAX_MAX_TOKENS: u32 = 8192;

/// Default `max_tokens` per `contracts/mcp/prism-mcp.schema.json`.
pub const DEFAULT_MAX_TOKENS: u32 = 2048;

/// Errors produced by `prism-distiller`.
#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum DistillerError {
    /// Returned when an action references an outdated `axtree_rev`.
    /// Maps directly to `PrismError::StaleAxTreeRev` / `ERR_STALE_AXTREE_REV`.
    #[error("stale AXTree revision: expected {expected}, current {current}")]
    StaleAxTreeRev { expected: u64, current: u64 },

    /// Returned when looking up a `target_id` that has not been distilled yet.
    #[error("target '{target_id}' has no distilled AXTree snapshot")]
    TargetNotFound { target_id: String },

    /// Returned when a `node_id` does not exist in the current revision of `target_id`.
    #[error("node #{node_id} not found in target '{target_id}' at rev {rev}")]
    NodeNotFound {
        target_id: String,
        rev: u64,
        node_id: u32,
    },

    /// Returned when a raw CDP `Accessibility.getFullAXTree` JSON payload cannot be parsed.
    #[error("invalid CDP AXTree payload: {0}")]
    InvalidCdpPayload(String),

    /// Returned when strict validation rejects an out-of-range `max_tokens`.
    #[error("invalid max_tokens {provided}: must be within {min}..={max}")]
    InvalidMaxTokens { provided: u32, min: u32, max: u32 },
}

/// Clamps `max_tokens` to the contract bounds `256..=8192`.
#[inline]
pub fn clamp_max_tokens(max_tokens: u32) -> u32 {
    max_tokens.clamp(MIN_MAX_TOKENS, MAX_MAX_TOKENS)
}

/// Strictly validates that `max_tokens` falls within `256..=8192`.
pub fn validate_max_tokens(max_tokens: u32) -> Result<u32, DistillerError> {
    if (MIN_MAX_TOKENS..=MAX_MAX_TOKENS).contains(&max_tokens) {
        Ok(max_tokens)
    } else {
        Err(DistillerError::InvalidMaxTokens {
            provided: max_tokens,
            min: MIN_MAX_TOKENS,
            max: MAX_MAX_TOKENS,
        })
    }
}
