//! `prism_mcp::PrismBackend` implementation for `PrismEngine`.
//!
//! SECURITY INVARIANT: Exposes ONLY the 6 contract tools defined in
//! `contracts/mcp/prism-mcp.schema.json`. NEVER exposes `update_security_policy`
//! or any method capable of mutating security settings.

use prism_mcp::{
    ActInput, ActOutput, ActionKind as McpActionKind, BrowserTarget as McpBrowserTarget,
    ListTargetsOutput, McpBackendError, PrismBackend, ReadMode as McpReadMode, ReadPageInput,
    ReadPageOutput, RiskTier as McpRiskTier, RunDslInput, RunDslOutput,
    ShieldMode as McpShieldMode, ShieldsControlInput, ShieldsControlOutput, SidePanelAction,
    SidePanelControlInput, SidePanelControlOutput, TargetKind as McpTargetKind,
};

use crate::storage::normalize_origin;
use crate::types::{
    ActionKind, ActionRequest, ActionResult, PrismError, ReadMode, ReadPageRequest, RiskTier,
    ShieldMode, SidePanelCommand, TargetKind,
};
use crate::PrismEngine;

pub fn map_prism_error_to_mcp(err: PrismError) -> McpBackendError {
    match err {
        PrismError::ZeroAiDomain => McpBackendError::zero_ai_domain(err.to_string()),
        PrismError::UserRejectedRedAction => {
            McpBackendError::user_rejected_red_action(err.to_string())
        }
        PrismError::StaleAxTreeRev => McpBackendError::stale_axtree_rev(err.to_string()),
        PrismError::TaintCrossOrigin => McpBackendError::taint_cross_origin(err.to_string()),
        PrismError::SidePanelAiDisabled => McpBackendError::sidepanel_ai_disabled(err.to_string()),
        PrismError::TargetNotFound => McpBackendError::TargetNotFound(err.to_string()),
        PrismError::DslStaticCheckFailed => McpBackendError::DslStaticCheckFailed(err.to_string()),
        PrismError::StepBudgetExceeded => McpBackendError::StepBudgetExceeded(err.to_string()),
        PrismError::RouterAllModelsFailed | PrismError::InternalError => {
            McpBackendError::Internal(err.to_string())
        }
    }
}

fn to_mcp_target_kind(kind: TargetKind) -> McpTargetKind {
    match kind {
        TargetKind::MainTab => McpTargetKind::MainTab,
        TargetKind::SidePanel => McpTargetKind::Sidepanel,
    }
}

fn from_mcp_read_mode(mode: McpReadMode) -> ReadMode {
    match mode {
        McpReadMode::Reader => ReadMode::Reader,
        McpReadMode::AxTree => ReadMode::AxTree,
    }
}

fn from_mcp_action_kind(action: McpActionKind) -> ActionKind {
    match action {
        McpActionKind::Click => ActionKind::Click,
        McpActionKind::Type => ActionKind::Type,
        McpActionKind::Scroll => ActionKind::Scroll,
        McpActionKind::Select => ActionKind::Select,
        McpActionKind::PressKey => ActionKind::PressKey,
        McpActionKind::Navigate => ActionKind::Navigate,
    }
}

fn to_mcp_risk_tier(tier: RiskTier) -> McpRiskTier {
    match tier {
        RiskTier::Green => McpRiskTier::Green,
        RiskTier::Yellow => McpRiskTier::Yellow,
        RiskTier::Red => McpRiskTier::Red,
    }
}

fn from_mcp_sidepanel_action(action: SidePanelAction) -> SidePanelCommand {
    match action {
        SidePanelAction::Open => SidePanelCommand::Open,
        SidePanelAction::Close => SidePanelCommand::Close,
        SidePanelAction::Navigate => SidePanelCommand::Navigate,
        SidePanelAction::ToggleAiRead => SidePanelCommand::ToggleAiRead,
    }
}

fn from_mcp_shield_mode(mode: McpShieldMode) -> ShieldMode {
    match mode {
        McpShieldMode::Standard => ShieldMode::Standard,
        McpShieldMode::Aggressive => ShieldMode::Aggressive,
        McpShieldMode::Paused => ShieldMode::Paused,
    }
}

fn to_mcp_shield_mode(mode: ShieldMode) -> McpShieldMode {
    match mode {
        ShieldMode::Standard => McpShieldMode::Standard,
        ShieldMode::Aggressive => McpShieldMode::Aggressive,
        ShieldMode::Paused => McpShieldMode::Paused,
    }
}

fn to_mcp_act_output(result: ActionResult) -> ActOutput {
    ActOutput {
        executed: result.executed,
        evaluated_tier: to_mcp_risk_tier(result.evaluated_tier),
        new_axtree_rev: result.new_axtree_rev,
        message: result.message,
    }
}

impl PrismBackend for PrismEngine {
    fn list_targets(&self) -> Result<ListTargetsOutput, McpBackendError> {
        let targets = PrismEngine::list_targets(self)
            .map_err(map_prism_error_to_mcp)?
            .into_iter()
            .map(|t| McpBrowserTarget {
                target_id: t.target_id,
                kind: to_mcp_target_kind(t.kind),
                url: t.url,
                title: t.title,
                is_active: t.is_active,
                is_zero_ai_blocked: t.is_zero_ai_blocked,
                ai_read_enabled: t.ai_read_enabled,
            })
            .collect();
        Ok(ListTargetsOutput { targets })
    }

    fn read_page(&self, input: ReadPageInput) -> Result<ReadPageOutput, McpBackendError> {
        let resp = PrismEngine::read_page(
            self,
            ReadPageRequest {
                target_id: input.target_id,
                mode: from_mcp_read_mode(input.mode),
                delta_since_rev: input.delta_since_rev,
                max_tokens: input.max_tokens,
            },
        )
        .map_err(map_prism_error_to_mcp)?;

        Ok(ReadPageOutput {
            target_id: resp.target_id,
            axtree_rev: resp.axtree_rev,
            content: resp.content,
            estimated_tokens: resp.estimated_tokens,
            is_delta: resp.is_delta,
        })
    }

    fn act(&self, input: ActInput) -> Result<ActOutput, McpBackendError> {
        let req = ActionRequest {
            target_id: input.target_id,
            axtree_rev: input.axtree_rev,
            action: from_mcp_action_kind(input.action),
            node_id: input.node_id,
            value: input.value,
            source_origin: input.source_origin,
        };
        let is_remote =
            PrismEngine::is_remote_strict_red_tier(self) || prism_mcp::is_current_request_remote();
        let result = PrismEngine::execute_action_with_source(self, &req, is_remote)
            .map_err(map_prism_error_to_mcp)?;

        Ok(to_mcp_act_output(result))
    }

    fn sidepanel_control(
        &self,
        input: SidePanelControlInput,
    ) -> Result<SidePanelControlOutput, McpBackendError> {
        // SEC-01 (AGENTS.md §3.2.1): Human UI-only security/privacy control boundary.
        // Fail-closed: MCP callers MUST NEVER enable Side Panel AI reading (`ai_read_enabled=true`)
        // or omit `ai_read_enabled` on `toggle_ai_read` (which could flip `false` -> `true`).
        // Only privilege-downgrading `toggle_ai_read(ai_read_enabled=false)` is allowed via MCP.
        if input.ai_read_enabled == Some(true)
            || (input.action == SidePanelAction::ToggleAiRead
                && input.ai_read_enabled != Some(false))
        {
            return Err(McpBackendError::sidepanel_ai_disabled(
                "Enabling Side Panel AI read permission is restricted to native human UI (ERR_SIDEPANEL_AI_DISABLED)",
            ));
        }

        let is_remote =
            PrismEngine::is_remote_strict_red_tier(self) || prism_mcp::is_current_request_remote();
        let result = PrismEngine::control_sidepanel_from_mcp_with_source(
            self,
            from_mcp_sidepanel_action(input.action),
            input.url,
            input.ai_read_enabled,
            is_remote,
        )
        .map_err(map_prism_error_to_mcp)?;

        Ok(SidePanelControlOutput {
            is_open: result.is_open,
            current_url: result.current_url,
            ai_read_enabled: result.ai_read_enabled,
        })
    }

    fn shields_control(
        &self,
        input: ShieldsControlInput,
    ) -> Result<ShieldsControlOutput, McpBackendError> {
        let normalized = normalize_origin(&input.origin);
        let (mode, updated) = match input.mode {
            Some(new_mode) => {
                let core_mode = from_mcp_shield_mode(new_mode);
                PrismEngine::set_shield_mode(self, normalized.clone(), core_mode);
                (new_mode, true)
            }
            None => {
                let current = PrismEngine::get_shield_mode(self, normalized.clone());
                (to_mcp_shield_mode(current), false)
            }
        };

        Ok(ShieldsControlOutput {
            origin: normalized,
            mode,
            updated,
        })
    }

    fn run_dsl(&self, input: RunDslInput) -> Result<RunDslOutput, McpBackendError> {
        // Hard cap MCP DSL execution at the contract ceiling (15 steps) even if Expert Mode is enabled.
        let bounded_steps = input.max_steps.clamp(1, prism_mcp::MAX_DSL_MAX_STEPS);
        let is_remote =
            PrismEngine::is_remote_strict_red_tier(self) || prism_mcp::is_current_request_remote();
        let results: Vec<ActOutput> =
            PrismEngine::run_dsl_with_source(self, input.dsl_source, bounded_steps, is_remote)
                .map_err(map_prism_error_to_mcp)?
                .into_iter()
                .map(to_mcp_act_output)
                .collect();

        Ok(RunDslOutput {
            steps_executed: results.len(),
            results,
        })
    }
}
