//! `prism-guard`: Deterministic Green/Yellow/Red Capability-Based Security Classifier,
//! Zero-AI domain blocker, Cross-Origin/Cross-Pane Taint Tracking, Security Expert Mode
//! auto-revert controller, and local append-only JSONL Audit Log.
//!
//! Policy contract: `contracts/security/zero_ai_domains.toml`
//! UniFFI contract: `contracts/uniffi/prism_core.udl`

pub mod audit;
pub mod config;
pub mod guard;
pub mod taint;
pub mod types;
pub mod zero_ai;

pub use audit::{
    format_utc_timestamp, AuditEventType, AuditLog, AuditLogEntry, DEFAULT_MAX_AUDIT_LOG_BYTES,
};
pub use config::{
    ExpertModeSection, PolicySection, RedTierRulesSection, ZeroAiConfig, ZeroAiDomainsSection,
};
pub use guard::SecurityGuard;
pub use taint::{
    canonical_origin, TaintAssessment, TaintSourceRecord, TaintTracker, DEFAULT_MAX_TAINT_RECORDS,
};
pub use types::{
    ActionContext, GuardActionKind, GuardDecision, GuardError, RedActionPolicy, RedActionPrompt,
    RiskTier, SecurityPolicyConfig, TargetKind, ALLOW_MCP_POLICY_MUTATION, DEFAULT_AGENT_STEPS,
    DEFAULT_AUTO_REVERT_MINUTES, MAX_AGENT_STEPS, MIN_AGENT_STEPS,
};
pub use zero_ai::{CompiledDomainRule, ZeroAiCheckResult, ZeroAiMatcher};

pub fn crate_name() -> &'static str {
    "prism-guard"
}

#[cfg(test)]
mod tests {
    use std::str::FromStr;

    use super::*;

    #[test]
    fn crate_sanity() {
        assert_eq!(crate_name(), "prism-guard");
        assert_eq!(
            RedActionPolicy::from_str("strict").unwrap(),
            RedActionPolicy::Strict
        );
        assert_eq!(
            RedActionPolicy::from_str("critical_only").unwrap(),
            RedActionPolicy::CriticalOnly
        );
        assert_eq!(
            RedActionPolicy::from_str("expert_auto_approve").unwrap(),
            RedActionPolicy::ExpertAutoApprove
        );
        assert!(RedActionPolicy::from_str("invalid").is_err());
    }
}
