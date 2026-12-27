use std::fmt;
use std::str::FromStr;

use serde::{Deserialize, Serialize};
use thiserror::Error;

/// Minimum allowed agent step budget.
pub const MIN_AGENT_STEPS: u8 = 1;
/// Default safe agent step budget (matches `contracts/security/zero_ai_domains.toml`).
pub const DEFAULT_AGENT_STEPS: u8 = 15;
/// Hard upper bound for agent steps even in Security Expert Mode.
pub const MAX_AGENT_STEPS: u8 = 100;
/// Default auto-revert timeout in minutes when guard policy is relaxed.
pub const DEFAULT_AUTO_REVERT_MINUTES: u32 = 30;
/// Non-negotiable invariant: MCP tools / DSL / webpage JS may NEVER mutate security policies.
pub const ALLOW_MCP_POLICY_MUTATION: bool = false;

/// Deterministic risk tier matching `contracts/uniffi/prism_core.udl`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub enum RiskTier {
    Green,
    Yellow,
    Red,
}

/// Red-tier confirmation policy matching `contracts/uniffi/prism_core.udl`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum RedActionPolicy {
    Strict,
    CriticalOnly,
    ExpertAutoApprove,
}

impl RedActionPolicy {
    /// Canonical lowercase snake_case name matching `contracts/security/zero_ai_domains.toml`.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Strict => "strict",
            Self::CriticalOnly => "critical_only",
            Self::ExpertAutoApprove => "expert_auto_approve",
        }
    }
}

impl fmt::Display for RedActionPolicy {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl FromStr for RedActionPolicy {
    type Err = GuardError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s.trim().to_ascii_lowercase().as_str() {
            "strict" => Ok(Self::Strict),
            "critical_only" | "criticalonly" => Ok(Self::CriticalOnly),
            "expert_auto_approve" | "expertautoapprove" => Ok(Self::ExpertAutoApprove),
            other => Err(GuardError::InvalidPolicyValue(format!(
                "unknown red_action_policy: '{other}'"
            ))),
        }
    }
}

/// Target surface kind matching `contracts/uniffi/prism_core.udl`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
pub enum TargetKind {
    #[default]
    MainTab,
    SidePanel,
}

impl TargetKind {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::MainTab => "main_tab",
            Self::SidePanel => "sidepanel",
        }
    }
}

/// Security policy configuration matching `contracts/uniffi/prism_core.udl` 1:1.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SecurityPolicyConfig {
    pub zero_ai_domains_enabled: bool,
    pub user_allowlist_domains: Vec<String>,
    pub red_action_policy: RedActionPolicy,
    pub cross_pane_taint_tracking_enabled: bool,
    pub max_agent_steps: u8,
    pub auto_revert_minutes: Option<u32>,
    pub auto_revert_on_window_close: bool,
}

impl Default for SecurityPolicyConfig {
    fn default() -> Self {
        Self::safe_default()
    }
}

impl SecurityPolicyConfig {
    /// Returns the Safe-by-Default security configuration.
    pub fn safe_default() -> Self {
        Self {
            zero_ai_domains_enabled: true,
            user_allowlist_domains: Vec::new(),
            red_action_policy: RedActionPolicy::Strict,
            cross_pane_taint_tracking_enabled: true,
            max_agent_steps: DEFAULT_AGENT_STEPS,
            auto_revert_minutes: Some(DEFAULT_AUTO_REVERT_MINUTES),
            auto_revert_on_window_close: true,
        }
    }

    /// Validates that `max_agent_steps` is strictly within `1..=max_ceiling` (capped at `100`).
    pub fn validate(&self) -> Result<(), GuardError> {
        self.validate_with_ceiling(MAX_AGENT_STEPS)
    }

    /// Validates against an explicit ceiling (which is itself capped at `MAX_AGENT_STEPS`).
    pub fn validate_with_ceiling(&self, ceiling: u8) -> Result<(), GuardError> {
        let effective_max = ceiling.clamp(MIN_AGENT_STEPS, MAX_AGENT_STEPS);
        if self.max_agent_steps < MIN_AGENT_STEPS || self.max_agent_steps > effective_max {
            return Err(GuardError::InvalidMaxAgentSteps {
                provided: self.max_agent_steps,
                min: MIN_AGENT_STEPS,
                max: effective_max,
            });
        }
        Ok(())
    }

    /// Returns a sanitized copy with `max_agent_steps` clamped to `1..=ceiling` (max 100)
    /// and empty/whitespace allowlist entries removed.
    pub fn sanitized(mut self, ceiling: u8) -> Self {
        let effective_max = ceiling.clamp(MIN_AGENT_STEPS, MAX_AGENT_STEPS);
        self.max_agent_steps = self.max_agent_steps.clamp(MIN_AGENT_STEPS, effective_max);
        let mut cleaned = Vec::with_capacity(self.user_allowlist_domains.len());
        for entry in self.user_allowlist_domains {
            let trimmed = entry.trim();
            if trimmed.is_empty() {
                continue;
            }
            if !cleaned
                .iter()
                .any(|existing: &String| existing.eq_ignore_ascii_case(trimmed))
            {
                cleaned.push(trimmed.to_string());
            }
        }
        self.user_allowlist_domains = cleaned;
        self
    }
}

/// High-level action kind evaluated by `SecurityGuard`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum GuardActionKind {
    // Green-tier baseline actions
    ListTargets,
    ReadPage,
    Scroll,
    // Yellow-tier baseline actions
    Click,
    Type,
    Select,
    PressKey,
    Navigate,
    SidePanelControl,
    ShieldsControl,
}

impl GuardActionKind {
    /// Returns the baseline deterministic risk tier before Red triggers or Taint checks.
    pub const fn baseline_tier(self) -> RiskTier {
        match self {
            Self::ListTargets | Self::ReadPage | Self::Scroll => RiskTier::Green,
            Self::Click
            | Self::Type
            | Self::Select
            | Self::PressKey
            | Self::Navigate
            | Self::SidePanelControl
            | Self::ShieldsControl => RiskTier::Yellow,
        }
    }

    /// Returns true if this action mutates page state, submits input, or triggers navigation.
    pub const fn is_interactive(self) -> bool {
        !matches!(self, Self::ListTargets | Self::ReadPage | Self::Scroll)
    }

    /// Returns true if this action can transmit or inject data into a target surface.
    pub const fn carries_data_flow(self) -> bool {
        matches!(
            self,
            Self::Type | Self::Select | Self::Click | Self::PressKey | Self::Navigate
        )
    }
}

/// Input context for evaluating a browser/agent action against `SecurityGuard`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ActionContext {
    pub target_url: String,
    pub target_pane: TargetKind,
    pub action_kind: GuardActionKind,
    pub action_summary: String,
    pub element_label: Option<String>,
    pub input_type: Option<String>,
    pub http_method: Option<String>,
    pub source_origin: Option<String>,
    pub source_pane: Option<TargetKind>,
}

impl ActionContext {
    /// Creates a minimal `ActionContext` targeting the main browser tab.
    pub fn new(
        target_url: impl Into<String>,
        action_kind: GuardActionKind,
        action_summary: impl Into<String>,
    ) -> Self {
        Self {
            target_url: target_url.into(),
            target_pane: TargetKind::MainTab,
            action_kind,
            action_summary: action_summary.into(),
            element_label: None,
            input_type: None,
            http_method: None,
            source_origin: None,
            source_pane: None,
        }
    }

    pub fn with_target_pane(mut self, pane: TargetKind) -> Self {
        self.target_pane = pane;
        self
    }

    pub fn with_element_label(mut self, label: impl Into<String>) -> Self {
        self.element_label = Some(label.into());
        self
    }

    pub fn with_input_type(mut self, input_type: impl Into<String>) -> Self {
        self.input_type = Some(input_type.into());
        self
    }

    pub fn with_http_method(mut self, method: impl Into<String>) -> Self {
        self.http_method = Some(method.into());
        self
    }

    pub fn with_source_origin(mut self, origin: impl Into<String>) -> Self {
        self.source_origin = Some(origin.into());
        self
    }

    pub fn with_source_pane(mut self, pane: TargetKind) -> Self {
        self.source_pane = Some(pane);
        self
    }
}

/// Payload for native AppKit Red-Action `NSPanel` confirmation (aligned with `prism_core.udl`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RedActionPrompt {
    pub prompt_id: String,
    pub target_domain: String,
    pub action_summary: String,
    pub element_label: Option<String>,
    pub source_origin: Option<String>,
    pub is_cross_origin_taint: bool,
}

/// Evaluation outcome returned by `SecurityGuard::evaluate_action`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GuardDecision {
    pub tier: RiskTier,
    pub allowed: bool,
    pub requires_prompt: bool,
    pub auto_approved_by_expert_mode: bool,
    pub is_cross_origin_taint: bool,
    pub is_cross_pane_taint: bool,
    pub is_critical_red: bool,
    pub target_domain: String,
    pub reasons: Vec<String>,
    pub prompt: Option<RedActionPrompt>,
}

/// Structured error type for `prism-guard`.
#[derive(Debug, Error)]
pub enum GuardError {
    #[error("target URL '{url}' is blocked by Zero-AI domain rule '{matched_pattern}'")]
    ZeroAiDomain {
        url: String,
        matched_pattern: String,
    },

    #[error("cross-origin or cross-pane taint detected (source: {source_origin:?}, target: '{target_origin}', cross_pane: {cross_pane})")]
    TaintCrossOrigin {
        source_origin: Option<String>,
        target_origin: String,
        cross_pane: bool,
    },

    #[error("invalid max_agent_steps {provided}: must be within {min}..={max}")]
    InvalidMaxAgentSteps { provided: u8, min: u8, max: u8 },

    #[error("invalid policy value: {0}")]
    InvalidPolicyValue(String),

    #[error("invalid zero-ai pattern '{pattern}': {reason}")]
    InvalidPattern { pattern: String, reason: String },

    #[error("security invariant violation: {0}")]
    InvariantViolation(String),

    #[error("failed to parse TOML security config: {0}")]
    ConfigParse(#[from] toml::de::Error),

    #[error("failed to read security config file: {0}")]
    ConfigIo(#[from] std::io::Error),

    #[error("audit log error: {0}")]
    AuditLogError(String),
}
