use std::fs;
use std::path::Path;
use std::str::FromStr;

use serde::{Deserialize, Serialize};

use crate::types::{
    GuardError, RedActionPolicy, SecurityPolicyConfig, MAX_AGENT_STEPS, MIN_AGENT_STEPS,
};

/// Complete parsed representation of `contracts/security/zero_ai_domains.toml`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ZeroAiConfig {
    pub policy: PolicySection,
    pub expert_mode: ExpertModeSection,
    pub zero_ai_domains: ZeroAiDomainsSection,
    pub red_tier_rules: RedTierRulesSection,
}

/// `[policy]` section of `zero_ai_domains.toml`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PolicySection {
    pub default_max_steps: u8,
    pub expert_max_steps_ceiling: u8,
    pub repeated_noop_abort_threshold: u8,
    pub esc_takeover_budget_ms: u64,
    pub enforce_cross_pane_taint_tracking: bool,
    pub default_red_action_policy: String,
}

/// `[expert_mode]` section of `zero_ai_domains.toml`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExpertModeSection {
    pub require_macos_touch_id_to_relax: bool,
    pub default_auto_revert_minutes: u32,
    pub auto_revert_on_window_close: bool,
    pub show_guard_relaxed_badge: bool,
    pub allow_mcp_policy_mutation: bool,
    pub audit_log_enabled: bool,
    #[serde(default)]
    pub user_allowlist_overrides: Vec<String>,
}

/// `[zero_ai_domains]` section of `zero_ai_domains.toml`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ZeroAiDomainsSection {
    pub patterns: Vec<String>,
}

/// `[red_tier_rules]` section of `zero_ai_domains.toml`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RedTierRulesSection {
    pub sensitive_input_types: Vec<String>,
    pub blocked_http_methods_without_approval: Vec<String>,
    pub high_risk_button_keywords: Vec<String>,
}

impl ZeroAiConfig {
    /// Parses and validates a `zero_ai_domains.toml` document from a UTF-8 string.
    pub fn from_toml_str(toml_str: &str) -> Result<Self, GuardError> {
        let cfg: Self = toml::from_str(toml_str)?;
        cfg.validate_invariants()?;
        Ok(cfg)
    }

    /// Loads and validates `zero_ai_domains.toml` from disk.
    pub fn from_file(path: impl AsRef<Path>) -> Result<Self, GuardError> {
        let raw = fs::read_to_string(path)?;
        Self::from_toml_str(&raw)
    }

    /// Enforces all non-negotiable security invariants defined by AGENTS.md and the TOML contract.
    pub fn validate_invariants(&self) -> Result<(), GuardError> {
        if self.expert_mode.allow_mcp_policy_mutation {
            return Err(GuardError::InvariantViolation(
                "allow_mcp_policy_mutation MUST remain false (MCP/LLM cannot mutate security policy)"
                    .to_string(),
            ));
        }

        if self.policy.expert_max_steps_ceiling < MIN_AGENT_STEPS
            || self.policy.expert_max_steps_ceiling > MAX_AGENT_STEPS
        {
            return Err(GuardError::InvalidMaxAgentSteps {
                provided: self.policy.expert_max_steps_ceiling,
                min: MIN_AGENT_STEPS,
                max: MAX_AGENT_STEPS,
            });
        }

        if self.policy.default_max_steps < MIN_AGENT_STEPS
            || self.policy.default_max_steps > self.policy.expert_max_steps_ceiling
        {
            return Err(GuardError::InvalidMaxAgentSteps {
                provided: self.policy.default_max_steps,
                min: MIN_AGENT_STEPS,
                max: self.policy.expert_max_steps_ceiling,
            });
        }

        // Ensure default_red_action_policy is a valid RedActionPolicy value.
        let _ = RedActionPolicy::from_str(&self.policy.default_red_action_policy)?;

        Ok(())
    }

    /// Builds the safe default `SecurityPolicyConfig` derived from this contract config.
    pub fn default_security_policy(&self) -> SecurityPolicyConfig {
        let red_action_policy = RedActionPolicy::from_str(&self.policy.default_red_action_policy)
            .unwrap_or(RedActionPolicy::Strict);
        SecurityPolicyConfig {
            zero_ai_domains_enabled: true,
            user_allowlist_domains: self.expert_mode.user_allowlist_overrides.clone(),
            red_action_policy,
            cross_pane_taint_tracking_enabled: self.policy.enforce_cross_pane_taint_tracking,
            max_agent_steps: self
                .policy
                .default_max_steps
                .clamp(MIN_AGENT_STEPS, self.effective_max_steps_ceiling()),
            auto_revert_minutes: Some(self.expert_mode.default_auto_revert_minutes),
            auto_revert_on_window_close: self.expert_mode.auto_revert_on_window_close,
        }
    }

    /// Effective ceiling for `max_agent_steps`, always clamped to `1..=100`.
    pub fn effective_max_steps_ceiling(&self) -> u8 {
        self.policy
            .expert_max_steps_ceiling
            .clamp(MIN_AGENT_STEPS, MAX_AGENT_STEPS)
    }
}
