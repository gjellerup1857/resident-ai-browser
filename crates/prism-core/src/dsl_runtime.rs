//! Bounded sandbox runtime wiring `prism-dsl` into `PrismEngine`,
//! `prism-guard`, and the 100ms `CancellationController`.

use prism_dsl::{
    execute_plan, interruptible_sleep, parse_and_verify, ActCommand, ActStepOutcome, DslError,
    DslExecError, DslRuntime, GuardBlockReason, ReadMode as DslReadMode, ReadStepOutcome,
    ScrollDirection, TargetRef, VerifyConfig,
};

use crate::browser_state::{ACTIVE_TAB_ALIAS, SIDEPANEL_TARGET_ID};
use crate::cancellation::ActiveRunHandle;
use crate::types::{
    ActionKind, ActionRequest, ActionResult, PrismError, ReadMode, ReadPageRequest,
};
use crate::PrismEngine;

pub fn map_dsl_error(err: DslError) -> PrismError {
    match err {
        DslError::StepBudgetExceeded { .. } => PrismError::StepBudgetExceeded,
        _ => PrismError::DslStaticCheckFailed,
    }
}

pub fn map_dsl_exec_error(err: DslExecError) -> PrismError {
    match err {
        DslExecError::GuardBlocked { reason, .. } => match reason {
            GuardBlockReason::ZeroAiDomain => PrismError::ZeroAiDomain,
            GuardBlockReason::UserRejectedRedAction => PrismError::UserRejectedRedAction,
            GuardBlockReason::TaintCrossOrigin => PrismError::TaintCrossOrigin,
            GuardBlockReason::SidePanelAiDisabled => PrismError::SidePanelAiDisabled,
        },
        DslExecError::StaleAxTreeRev { .. } => PrismError::StaleAxTreeRev,
        DslExecError::TargetNotFound { .. } => PrismError::TargetNotFound,
        DslExecError::StepBudgetExceeded { .. } => PrismError::StepBudgetExceeded,
        DslExecError::Cancelled { step_index } => {
            tracing::warn!(
                step_index,
                "DSL execution aborted via Esc hardware takeover"
            );
            PrismError::InternalError
        }
        DslExecError::RepeatedNoopAbort { .. } | DslExecError::RuntimeFailure { .. } => {
            PrismError::InternalError
        }
    }
}

fn map_prism_err_to_dsl_exec(err: PrismError, target: &str) -> DslExecError {
    match err {
        PrismError::ZeroAiDomain => DslExecError::GuardBlocked {
            reason: GuardBlockReason::ZeroAiDomain,
            detail: err.to_string(),
        },
        PrismError::UserRejectedRedAction => DslExecError::GuardBlocked {
            reason: GuardBlockReason::UserRejectedRedAction,
            detail: err.to_string(),
        },
        PrismError::TaintCrossOrigin => DslExecError::GuardBlocked {
            reason: GuardBlockReason::TaintCrossOrigin,
            detail: err.to_string(),
        },
        PrismError::SidePanelAiDisabled => DslExecError::GuardBlocked {
            reason: GuardBlockReason::SidePanelAiDisabled,
            detail: err.to_string(),
        },
        PrismError::StaleAxTreeRev => DslExecError::StaleAxTreeRev {
            detail: err.to_string(),
        },
        PrismError::TargetNotFound => DslExecError::TargetNotFound {
            target: target.to_string(),
        },
        PrismError::StepBudgetExceeded => DslExecError::StepBudgetExceeded {
            step_index: 0,
            max_steps: 0,
        },
        other => DslExecError::RuntimeFailure {
            message: other.to_string(),
        },
    }
}

struct EngineDslRuntime<'a> {
    engine: &'a PrismEngine,
    run_handle: ActiveRunHandle,
    current_target: String,
    current_rev: Option<u64>,
    results: Vec<ActionResult>,
    is_remote: bool,
}

impl<'a> EngineDslRuntime<'a> {
    fn new(engine: &'a PrismEngine, run_handle: ActiveRunHandle, is_remote: bool) -> Self {
        Self {
            engine,
            run_handle,
            current_target: ACTIVE_TAB_ALIAS.to_string(),
            current_rev: None,
            results: Vec::new(),
            is_remote,
        }
    }

    fn resolve_target_rev(&mut self) -> Result<u64, DslExecError> {
        if let Some(rev) = self.current_rev {
            return Ok(rev);
        }
        let rev = self
            .engine
            .current_target_rev(&self.current_target)
            .map_err(|e| map_prism_err_to_dsl_exec(e, &self.current_target))?;
        self.current_rev = Some(rev);
        Ok(rev)
    }
}

impl DslRuntime for EngineDslRuntime<'_> {
    fn use_target(&mut self, target: &TargetRef) -> Result<(), DslExecError> {
        let resolved_id = match target {
            TargetRef::ActiveTab => ACTIVE_TAB_ALIAS.to_string(),
            TargetRef::SidePanel => SIDEPANEL_TARGET_ID.to_string(),
            TargetRef::TabId(id) => id.clone(),
        };
        let rev = self
            .engine
            .current_target_rev(&resolved_id)
            .map_err(|e| map_prism_err_to_dsl_exec(e, &resolved_id))?;
        self.current_target = resolved_id;
        self.current_rev = Some(rev);
        Ok(())
    }

    fn read(&mut self, mode: DslReadMode) -> Result<ReadStepOutcome, DslExecError> {
        let core_mode = match mode {
            DslReadMode::Reader => ReadMode::Reader,
            DslReadMode::AxTree => ReadMode::AxTree,
        };
        let resp = self
            .engine
            .read_page(ReadPageRequest {
                target_id: self.current_target.clone(),
                mode: core_mode,
                delta_since_rev: None,
                max_tokens: 2048,
            })
            .map_err(|e| map_prism_err_to_dsl_exec(e, &self.current_target))?;

        self.current_rev = Some(resp.axtree_rev);
        Ok(ReadStepOutcome {
            axtree_rev: Some(resp.axtree_rev),
            content: Some(resp.content),
        })
    }

    fn act(&mut self, command: &ActCommand) -> Result<ActStepOutcome, DslExecError> {
        let rev = self.resolve_target_rev()?;
        let (action, node_id, value) = match command {
            ActCommand::Click { node_id } => (ActionKind::Click, Some(*node_id), None),
            ActCommand::Type { node_id, text } => {
                (ActionKind::Type, Some(*node_id), Some(text.clone()))
            }
            ActCommand::Select { node_id, value } => {
                (ActionKind::Select, Some(*node_id), Some(value.clone()))
            }
            ActCommand::Scroll { direction, amount } => {
                let dir = match direction {
                    ScrollDirection::Up => "up",
                    ScrollDirection::Down => "down",
                };
                (ActionKind::Scroll, None, Some(format!("{dir}:{amount}")))
            }
            ActCommand::Press { key } => (ActionKind::PressKey, None, Some(key.clone())),
            ActCommand::Navigate { url } => (ActionKind::Navigate, None, Some(url.clone())),
        };

        let req = ActionRequest {
            target_id: self.current_target.clone(),
            axtree_rev: rev,
            action,
            node_id,
            value,
            source_origin: None,
        };
        let result = self
            .engine
            .execute_action_with_source(&req, self.is_remote)
            .map_err(|e| map_prism_err_to_dsl_exec(e, &self.current_target))?;

        self.current_rev = Some(result.new_axtree_rev);
        let outcome = ActStepOutcome {
            executed: result.executed,
            had_effect: result.executed,
            new_axtree_rev: Some(result.new_axtree_rev),
            message: result.message.clone(),
        };
        self.results.push(result);
        Ok(outcome)
    }

    fn wait_ms(&mut self, duration_ms: u64) -> Result<(), DslExecError> {
        interruptible_sleep(duration_ms, || self.is_cancelled())
    }

    fn is_cancelled(&self) -> bool {
        self.run_handle.is_cancelled()
    }
}

/// Parse, statically verify, and execute a Browser Action DSL script within `PrismEngine`.
pub fn run_dsl_on_engine(
    engine: &PrismEngine,
    dsl_source: &str,
    caller_max_steps: u8,
    policy_ceiling: u8,
) -> Result<Vec<ActionResult>, PrismError> {
    run_dsl_on_engine_with_source(engine, dsl_source, caller_max_steps, policy_ceiling, false)
}

/// Parse, statically verify, and execute a Browser Action DSL script within `PrismEngine`,
/// propagating `is_remote` to every underlying guarded action so remote callers cannot bypass
/// strict Red-tier human approval via DSL.
pub fn run_dsl_on_engine_with_source(
    engine: &PrismEngine,
    dsl_source: &str,
    caller_max_steps: u8,
    policy_ceiling: u8,
    is_remote: bool,
) -> Result<Vec<ActionResult>, PrismError> {
    let config = VerifyConfig::expert_mode(caller_max_steps, policy_ceiling);
    let plan = parse_and_verify(dsl_source, &config).map_err(map_dsl_error)?;

    let run_guard = engine.cancellation_controller().begin_run();
    let mut runtime = EngineDslRuntime::new(engine, run_guard.handle().clone(), is_remote);

    execute_plan(&plan, &mut runtime).map_err(map_dsl_exec_error)?;
    Ok(runtime.results)
}
