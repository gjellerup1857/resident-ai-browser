//! Adapter wiring `prism-guard` (`SecurityGuard`, `AuditLog`, `ZeroAiMatcher`, `TaintTracker`)
//! into `prism-core`'s UniFFI contract types.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use prism_guard::{
    AuditLog, GuardActionKind, GuardError, RedActionPolicy as GuardRedActionPolicy,
    RedActionPrompt as GuardRedActionPrompt, RiskTier as GuardRiskTier, SecurityGuard,
    SecurityPolicyConfig as GuardSecurityPolicyConfig, TargetKind as GuardTargetKind,
};

use crate::types::{
    ActionKind, PrismError, RedActionPolicy, RedActionPrompt, RiskTier, SecurityPolicyConfig,
    TargetKind,
};

/// Embedded Single Source of Truth fallback if a caller passes a non-existent path.
const EMBEDDED_ZERO_AI_TOML: &str =
    include_str!("../../../contracts/security/zero_ai_domains.toml");

static EPHEMERAL_AUDIT_SEQ: AtomicU64 = AtomicU64::new(1);

/// Construct `SecurityGuard` from `zero_ai_config_path` (falling back to embedded contract TOML
/// on missing file, never failing open) and attach a local append-only `AuditLog`.
pub fn build_security_guard(data_dir: &str, zero_ai_config_path: &str) -> SecurityGuard {
    let audit_path = resolve_audit_log_path(data_dir);
    let audit_log = Some(AuditLog::new(audit_path));

    let path = Path::new(zero_ai_config_path.trim());
    if !zero_ai_config_path.trim().is_empty() && path.is_file() {
        match SecurityGuard::from_file(path, audit_log.clone()) {
            Ok(guard) => return guard,
            Err(err) => {
                tracing::error!(
                    error = %err,
                    path = %path.display(),
                    "Failed to load zero_ai_config_path; falling back to embedded contract TOML"
                );
            }
        }
    }

    SecurityGuard::from_toml_str(EMBEDDED_ZERO_AI_TOML, audit_log)
        .expect("embedded contracts/security/zero_ai_domains.toml must always parse and validate")
}

fn resolve_audit_log_path(data_dir: &str) -> PathBuf {
    let trimmed = data_dir.trim();
    if trimmed.is_empty() || trimmed == ":memory:" {
        let seq = EPHEMERAL_AUDIT_SEQ.fetch_add(1, Ordering::Relaxed);
        std::env::temp_dir().join(format!(
            "prism-core-audit-{}-{seq}.jsonl",
            std::process::id()
        ))
    } else {
        Path::new(trimmed).join("security_audit.jsonl")
    }
}

pub fn to_guard_target_kind(kind: TargetKind) -> GuardTargetKind {
    match kind {
        TargetKind::MainTab => GuardTargetKind::MainTab,
        TargetKind::SidePanel => GuardTargetKind::SidePanel,
    }
}

pub fn to_guard_action_kind(action: ActionKind) -> GuardActionKind {
    match action {
        ActionKind::Click => GuardActionKind::Click,
        ActionKind::Type => GuardActionKind::Type,
        ActionKind::Scroll => GuardActionKind::Scroll,
        ActionKind::Select => GuardActionKind::Select,
        ActionKind::PressKey => GuardActionKind::PressKey,
        ActionKind::Navigate => GuardActionKind::Navigate,
    }
}

pub fn from_guard_risk_tier(tier: GuardRiskTier) -> RiskTier {
    match tier {
        GuardRiskTier::Green => RiskTier::Green,
        GuardRiskTier::Yellow => RiskTier::Yellow,
        GuardRiskTier::Red => RiskTier::Red,
    }
}

pub fn to_guard_red_policy(policy: RedActionPolicy) -> GuardRedActionPolicy {
    match policy {
        RedActionPolicy::Strict => GuardRedActionPolicy::Strict,
        RedActionPolicy::CriticalOnly => GuardRedActionPolicy::CriticalOnly,
        RedActionPolicy::ExpertAutoApprove => GuardRedActionPolicy::ExpertAutoApprove,
    }
}

pub fn from_guard_red_policy(policy: GuardRedActionPolicy) -> RedActionPolicy {
    match policy {
        GuardRedActionPolicy::Strict => RedActionPolicy::Strict,
        GuardRedActionPolicy::CriticalOnly => RedActionPolicy::CriticalOnly,
        GuardRedActionPolicy::ExpertAutoApprove => RedActionPolicy::ExpertAutoApprove,
    }
}

pub fn to_guard_policy_config(cfg: &SecurityPolicyConfig) -> GuardSecurityPolicyConfig {
    GuardSecurityPolicyConfig {
        zero_ai_domains_enabled: cfg.zero_ai_domains_enabled,
        user_allowlist_domains: cfg.user_allowlist_domains.clone(),
        red_action_policy: to_guard_red_policy(cfg.red_action_policy),
        cross_pane_taint_tracking_enabled: cfg.cross_pane_taint_tracking_enabled,
        max_agent_steps: cfg.max_agent_steps,
        auto_revert_minutes: cfg.auto_revert_minutes,
        auto_revert_on_window_close: cfg.auto_revert_on_window_close,
    }
}

pub fn from_guard_policy_config(cfg: &GuardSecurityPolicyConfig) -> SecurityPolicyConfig {
    SecurityPolicyConfig {
        zero_ai_domains_enabled: cfg.zero_ai_domains_enabled,
        user_allowlist_domains: cfg.user_allowlist_domains.clone(),
        red_action_policy: from_guard_red_policy(cfg.red_action_policy),
        cross_pane_taint_tracking_enabled: cfg.cross_pane_taint_tracking_enabled,
        max_agent_steps: cfg.max_agent_steps,
        auto_revert_minutes: cfg.auto_revert_minutes,
        auto_revert_on_window_close: cfg.auto_revert_on_window_close,
    }
}

pub fn from_guard_prompt(prompt: GuardRedActionPrompt) -> RedActionPrompt {
    RedActionPrompt {
        prompt_id: prompt.prompt_id,
        target_domain: prompt.target_domain,
        action_summary: prompt.action_summary,
        element_label: prompt.element_label,
        source_origin: prompt.source_origin,
        is_cross_origin_taint: prompt.is_cross_origin_taint,
    }
}

pub fn map_guard_error(err: GuardError) -> PrismError {
    match err {
        GuardError::ZeroAiDomain { .. } => PrismError::ZeroAiDomain,
        GuardError::TaintCrossOrigin { .. } => PrismError::TaintCrossOrigin,
        GuardError::InvalidMaxAgentSteps { .. } => PrismError::StepBudgetExceeded,
        _ => PrismError::InternalError,
    }
}
