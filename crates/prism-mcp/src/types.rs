//! Strongly typed DTOs and the [`PrismBackend`] trait bridging `prism-mcp` to `prism-core`.
//!
//! All field names and enum encodings match `contracts/mcp/prism-mcp.schema.json`.
//!
//! Security invariant: [`PrismBackend`] intentionally exposes ONLY the 6 contract tools.
//! Security policy mutation (`update_security_policy`) MUST NEVER be added to this trait.

use serde::{Deserialize, Serialize};

use crate::error::McpBackendError;

/// Kind of browser target exposed to MCP clients.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TargetKind {
    MainTab,
    Sidepanel,
}

/// Metadata for a single open browser target (`prism_list_targets` output item).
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

/// Output payload for `prism_list_targets`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ListTargetsOutput {
    pub targets: Vec<BrowserTarget>,
}

/// Page extraction mode for `prism_read_page`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ReadMode {
    Reader,
    #[default]
    AxTree,
}

/// Validated input for `prism_read_page`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReadPageInput {
    pub target_id: String,
    pub mode: ReadMode,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub delta_since_rev: Option<u64>,
    pub max_tokens: u32,
}

/// Output payload for `prism_read_page`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReadPageOutput {
    pub target_id: String,
    pub axtree_rev: u64,
    pub content: String,
    pub estimated_tokens: u32,
    pub is_delta: bool,
}

/// Atomic browser action kind for `prism_act`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ActionKind {
    Click,
    Type,
    Scroll,
    Select,
    PressKey,
    Navigate,
}

/// Evaluated security risk tier returned by action execution.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum RiskTier {
    Green,
    Yellow,
    Red,
}

/// Validated input for `prism_act`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ActInput {
    pub target_id: String,
    pub axtree_rev: u64,
    pub action: ActionKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub node_id: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_origin: Option<String>,
}

/// Output payload for `prism_act` and per-step results of `prism_run_dsl`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ActOutput {
    pub executed: bool,
    pub evaluated_tier: RiskTier,
    pub new_axtree_rev: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}

/// Command for `prism_sidepanel_control`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SidePanelAction {
    Open,
    Close,
    Navigate,
    ToggleAiRead,
}

/// Validated input for `prism_sidepanel_control`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SidePanelControlInput {
    pub action: SidePanelAction,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ai_read_enabled: Option<bool>,
}

impl SidePanelControlInput {
    /// Fail-closed SEC-01 / CR-02 security invariant: MCP callers MUST NEVER enable Side Panel
    /// AI reading (`ai_read_enabled == Some(true)`) or call `toggle_ai_read` without explicitly
    /// passing `ai_read_enabled == Some(false)`. Enabling AI Read is strictly human UI-only.
    pub fn ensure_mcp_allowed(&self) -> Result<(), McpBackendError> {
        if self.ai_read_enabled == Some(true)
            || (self.action == SidePanelAction::ToggleAiRead && self.ai_read_enabled != Some(false))
        {
            return Err(McpBackendError::sidepanel_ai_disabled(
                "Enabling Side Panel AI read permission is restricted to native human UI (ERR_SIDEPANEL_AI_DISABLED)",
            ));
        }
        Ok(())
    }
}

/// Output payload for `prism_sidepanel_control`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SidePanelControlOutput {
    pub is_open: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub current_url: Option<String>,
    pub ai_read_enabled: bool,
}

/// Prism Shields blocking level for `prism_shields_control`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ShieldMode {
    Standard,
    Aggressive,
    Paused,
}

/// Validated input for `prism_shields_control`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShieldsControlInput {
    pub origin: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mode: Option<ShieldMode>,
}

/// Output payload for `prism_shields_control`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShieldsControlOutput {
    pub origin: String,
    pub mode: ShieldMode,
    pub updated: bool,
}

/// Validated input for `prism_run_dsl`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RunDslInput {
    pub dsl_source: String,
    pub max_steps: u8,
}

/// Output payload for `prism_run_dsl`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RunDslOutput {
    pub steps_executed: usize,
    pub results: Vec<ActOutput>,
}

/// Thread-safe backend abstraction implemented by `prism-core::PrismEngine` (and test doubles).
///
/// The MCP dispatcher invokes these methods via `tokio::task::spawn_blocking` so synchronous
/// engine operations (SQLite, CDP roundtrips, or native AppKit Red-action `NSPanel` prompts)
/// never block the Tokio async runtime.
///
/// **Security invariant**: This trait MUST NOT include any method capable of mutating security
/// policy settings (such as `update_security_policy`).
pub trait PrismBackend: Send + Sync + 'static {
    fn list_targets(&self) -> Result<ListTargetsOutput, McpBackendError>;

    fn read_page(&self, input: ReadPageInput) -> Result<ReadPageOutput, McpBackendError>;

    fn act(&self, input: ActInput) -> Result<ActOutput, McpBackendError>;

    fn sidepanel_control(
        &self,
        input: SidePanelControlInput,
    ) -> Result<SidePanelControlOutput, McpBackendError>;

    fn shields_control(
        &self,
        input: ShieldsControlInput,
    ) -> Result<ShieldsControlOutput, McpBackendError>;

    fn run_dsl(&self, input: RunDslInput) -> Result<RunDslOutput, McpBackendError>;
}
