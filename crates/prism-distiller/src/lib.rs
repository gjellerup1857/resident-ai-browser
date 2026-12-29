//! `prism-distiller`: Semantic Reader Markdown distiller & Viewport-Scoped Interactive AXTree
//! with revision locking and Delta Diffing.
//!
//! Target: `>= 85%` token reduction with compact short integer `node_id` mappings,
//! bilingual (Latin + CJK) token estimation, `[來源 N]` citation anchors, and strict
//! `axtree_rev` revision lock validation.

pub mod axtree;
pub mod error;
pub mod reader;
pub mod tokens;

pub use axtree::{
    AxTreeDelta, AxTreeDistillRequest, AxTreeDistiller, AxTreeOutput, CdpAxNode, CdpAxProperty,
    CdpAxTree, CdpAxValue, DistilledNode, DomNodeInput, SupplementalDomNode, ViewportRect,
};
pub use error::{
    clamp_max_tokens, validate_max_tokens, DistillerError, DEFAULT_MAX_TOKENS, MAX_MAX_TOKENS,
    MIN_MAX_TOKENS,
};
pub use reader::{
    ReaderDistiller, ReaderOptions, ReaderOutput, SourceCitation, MAX_READER_INPUT_BYTES,
};
pub use tokens::{estimate_tokens, truncate_to_tokens};

pub fn crate_name() -> &'static str {
    "prism-distiller"
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_sanity() {
        assert_eq!(crate_name(), "prism-distiller");
    }
}
