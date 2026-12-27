//! Core types aligned 1:1 with `contracts/uniffi/prism_core.udl`,
//! plus internal state/hibernation models.

use serde::{Deserialize, Serialize};
use thiserror::Error;

/// Error enum exposed across UniFFI (`contracts/uniffi/prism_core.udl`).
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum PrismError {
    #[error("Zero-AI domain policy blocked access (ERR_ZERO_AI_DOMAIN)")]
    ZeroAiDomain,
    #[error(
        "User rejected or timed out Red-tier action confirmation (ERR_USER_REJECTED_RED_ACTION)"
    )]
    UserRejectedRedAction,
    #[error("Stale AXTree revision; page mutated since last read (ERR_STALE_AXTREE_REV)")]
    StaleAxTreeRev,
    #[error("Cross-origin or cross-pane sensitive data taint detected (ERR_TAINT_CROSS_ORIGIN)")]
    TaintCrossOrigin,
    #[error("AI read permission is disabled on Side Panel (ERR_SIDEPANEL_AI_DISABLED)")]
    SidePanelAiDisabled,
    #[error("Requested browser target was not found")]
    TargetNotFound,
    #[error("DSL script failed syntax parsing or static safety verification")]
    DslStaticCheckFailed,
    #[error("Agent or DSL execution exceeded configured step budget")]
    StepBudgetExceeded,
    #[error("All candidate LLM models failed or were circuit-broken")]
    RouterAllModelsFailed,
    #[error("Internal engine error")]
    InternalError,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum TargetKind {
    MainTab,
    SidePanel,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ReadMode {
    Reader,
    AxTree,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ActionKind {
    Click,
    Type,
    Scroll,
    Select,
    PressKey,
    Navigate,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum RiskTier {
    Green,
    Yellow,
    Red,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ShieldMode {
    Standard,
    Aggressive,
    Paused,
}

impl ShieldMode {
    pub fn as_str(&self) -> &'static str {
        match self {
            ShieldMode::Standard => "standard",
            ShieldMode::Aggressive => "aggressive",
            ShieldMode::Paused => "paused",
        }
    }

    pub fn parse_str(value: &str) -> Option<Self> {
        match value.trim().to_ascii_lowercase().as_str() {
            "standard" => Some(ShieldMode::Standard),
            "aggressive" => Some(ShieldMode::Aggressive),
            "paused" => Some(ShieldMode::Paused),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum SidePanelCommand {
    Open,
    Close,
    Navigate,
    ToggleAiRead,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BrowserTarget {
    pub target_id: String,
    pub kind: TargetKind,
    pub url: String,
    pub title: String,
    pub is_active: bool,
    pub is_zero_ai_blocked: bool,
    pub ai_read_enabled: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReadPageRequest {
    pub target_id: String,
    pub mode: ReadMode,
    pub delta_since_rev: Option<u64>,
    pub max_tokens: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReadPageResponse {
    pub target_id: String,
    pub axtree_rev: u64,
    pub content: String,
    pub estimated_tokens: u32,
    pub is_delta: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ActionRequest {
    pub target_id: String,
    pub axtree_rev: u64,
    pub action: ActionKind,
    pub node_id: Option<u32>,
    pub value: Option<String>,
    pub source_origin: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ActionResult {
    pub executed: bool,
    pub evaluated_tier: RiskTier,
    pub new_axtree_rev: u64,
    pub message: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RedActionPrompt {
    pub prompt_id: String,
    pub target_domain: String,
    pub action_summary: String,
    pub element_label: Option<String>,
    pub source_origin: Option<String>,
    pub is_cross_origin_taint: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShieldDecision {
    pub block: bool,
    pub matched_rule: Option<String>,
    pub redirect_url: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SidePanelResult {
    pub is_open: bool,
    pub current_url: Option<String>,
    pub ai_read_enabled: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum RedActionPolicy {
    Strict,
    CriticalOnly,
    ExpertAutoApprove,
}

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
        Self {
            zero_ai_domains_enabled: true,
            user_allowlist_domains: Vec::new(),
            red_action_policy: RedActionPolicy::Strict,
            cross_pane_taint_tracking_enabled: true,
            max_agent_steps: 15,
            auto_revert_minutes: Some(30),
            auto_revert_on_window_close: true,
        }
    }
}

/// Native macOS AppKit callback for unforgeable Red-Tier NSPanel confirmation.
pub trait NativeSecurityUiCallback: Send + Sync {
    fn request_red_action_approval(&self, prompt: RedActionPrompt) -> bool;
}

/// Raw form field captured before tab hibernation; filtered strictly before SQLite persistence.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RawFormField {
    pub name: String,
    pub id: String,
    pub input_type: String,
    pub autocomplete: Option<String>,
    pub value: String,
}

/// Sanitized non-sensitive form field safe to persist for tab hibernation restore.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SafeFormField {
    pub name: String,
    pub id: String,
    pub value: String,
}

/// Non-sensitive tab hibernation state snapshot stored in SQLite.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TabHibernationSnapshot {
    pub tab_id: String,
    pub url: String,
    pub title: String,
    pub scroll_x: f64,
    pub scroll_y: f64,
    pub form_fields: Vec<SafeFormField>,
    pub thumbnail_path: Option<String>,
    pub hibernated_at_epoch_secs: i64,
}
