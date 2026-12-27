use std::thread;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use crate::ast::{ActCommand, ReadMode, TargetRef};
use crate::error::DslExecError;
use crate::verifier::{PlanStep, VerifiedPlan};

/// 預設連續無效動作（no-op）安全中止門檻（對齊 `contracts/security/zero_ai_domains.toml`）。
pub const DEFAULT_REPEATED_NOOP_ABORT_THRESHOLD: usize = 3;

/// `interruptible_sleep` 輪詢取消令牌的單次切片時間（10ms，確保滿足 100ms Esc 硬體接管預算）。
const INTERRUPTIBLE_SLEEP_SLICE_MS: u64 = 10;

/// 沙盒直譯器執行組態。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ExecConfig {
    /// 連續無效動作（no-op）達到此次數即自動中止（必須 >= 1，預設 3）。
    pub repeated_noop_abort_threshold: usize,
}

impl Default for ExecConfig {
    fn default() -> Self {
        Self {
            repeated_noop_abort_threshold: DEFAULT_REPEATED_NOOP_ABORT_THRESHOLD,
        }
    }
}

/// 執行 `read` 步驟後的回傳結果。
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ReadStepOutcome {
    pub axtree_rev: Option<u64>,
    pub content: Option<String>,
}

/// 執行原子動作（`click` / `type` / `select` / `scroll` / `press` / `navigate`）後的回傳結果。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ActStepOutcome {
    /// 動作是否實際通過執行（對應 UDL `ActionResult.executed`）。
    pub executed: bool,
    /// 動作是否產生有效狀態變化；若為 `false`（或 `executed == false`）將累加連續 no-op 計數。
    pub had_effect: bool,
    /// 動作執行後的最新 AXTree 版本號（若有）。
    pub new_axtree_rev: Option<u64>,
    /// 附加執行說明或摘要訊息。
    pub message: Option<String>,
}

impl ActStepOutcome {
    /// 建立一個成功且產生有效變化的動作結果。
    pub fn effective(new_axtree_rev: Option<u64>) -> Self {
        Self {
            executed: true,
            had_effect: true,
            new_axtree_rev,
            message: None,
        }
    }

    /// 建立一個無效動作（no-op）結果，將計入連續 no-op 中止門檻。
    pub fn noop(message: impl Into<String>) -> Self {
        Self {
            executed: false,
            had_effect: false,
            new_axtree_rev: None,
            message: Some(message.into()),
        }
    }

    /// 判斷此結果是否屬於無效動作（no-op）。
    pub fn is_noop(&self) -> bool {
        !self.executed || !self.had_effect
    }
}

/// 單步執行追蹤結果。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum StepOutcome {
    TargetSwitched,
    Read(ReadStepOutcome),
    Act(ActStepOutcome),
    Waited { duration_ms: u64 },
}

/// 單步執行稽核軌跡。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct StepTrace {
    pub step_index: usize,
    pub step: PlanStep,
    pub outcome: StepOutcome,
}

/// 沙盒執行完成報告。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ExecutionReport {
    pub steps_executed: usize,
    pub total_wait_ms: u64,
    pub traces: Vec<StepTrace>,
}

/// 由 `prism-core` 或測試替身實作的沙盒執行環境介面。
///
/// 安全契約：
/// - `act()` 必須將每次動作交由 `prism-guard` 判定風險等級，Red-tier 必須觸發原生 `NSPanel` 確認。
/// - `is_cancelled()` 必須連結 `Esc` 硬體接管取消令牌（100ms 內中止）。
pub trait DslRuntime {
    fn use_target(&mut self, target: &TargetRef) -> Result<(), DslExecError>;
    fn read(&mut self, mode: ReadMode) -> Result<ReadStepOutcome, DslExecError>;
    fn act(&mut self, command: &ActCommand) -> Result<ActStepOutcome, DslExecError>;
    fn wait_ms(&mut self, duration_ms: u64) -> Result<(), DslExecError>;
    fn is_cancelled(&self) -> bool;
}

/// 使用預設執行組態（連續 3 次 no-op 自動中止）執行已通過靜態驗證的 `VerifiedPlan`。
pub fn execute_plan<R: DslRuntime>(
    plan: &VerifiedPlan,
    runtime: &mut R,
) -> Result<ExecutionReport, DslExecError> {
    execute_plan_with_config(plan, runtime, &ExecConfig::default())
}

/// 使用指定執行組態執行已通過靜態驗證的 `VerifiedPlan`。
pub fn execute_plan_with_config<R: DslRuntime>(
    plan: &VerifiedPlan,
    runtime: &mut R,
    config: &ExecConfig,
) -> Result<ExecutionReport, DslExecError> {
    let noop_threshold = config.repeated_noop_abort_threshold.max(1);
    let max_steps = plan.effective_max_steps();

    let mut traces = Vec::with_capacity(plan.total_steps());
    let mut consecutive_noops: usize = 0;
    let mut total_wait_ms: u64 = 0;

    if runtime.is_cancelled() {
        return Err(DslExecError::Cancelled { step_index: 0 });
    }

    for (step_index, step) in plan.steps().iter().enumerate() {
        // 防禦性雙重步數上限檢查
        if step_index >= max_steps {
            return Err(DslExecError::StepBudgetExceeded {
                step_index,
                max_steps,
            });
        }

        // 每步執行前強制檢查取消令牌（確保 Esc 100ms 硬體接管）
        if runtime.is_cancelled() {
            return Err(DslExecError::Cancelled { step_index });
        }

        let outcome = match step {
            PlanStep::Use { target, .. } => {
                runtime
                    .use_target(target)
                    .map_err(|err| normalize_cancel_step(err, step_index))?;
                StepOutcome::TargetSwitched
            }
            PlanStep::Read { mode, .. } => {
                let read_outcome = runtime
                    .read(*mode)
                    .map_err(|err| normalize_cancel_step(err, step_index))?;
                StepOutcome::Read(read_outcome)
            }
            PlanStep::Act { command, .. } => {
                let act_outcome = runtime
                    .act(command)
                    .map_err(|err| normalize_cancel_step(err, step_index))?;
                if act_outcome.is_noop() {
                    consecutive_noops += 1;
                    if consecutive_noops >= noop_threshold {
                        return Err(DslExecError::RepeatedNoopAbort {
                            consecutive_noops,
                            threshold: noop_threshold,
                            step_index,
                        });
                    }
                } else {
                    consecutive_noops = 0;
                }
                StepOutcome::Act(act_outcome)
            }
            PlanStep::Wait { duration_ms, .. } => {
                runtime
                    .wait_ms(*duration_ms)
                    .map_err(|err| normalize_cancel_step(err, step_index))?;
                if runtime.is_cancelled() {
                    return Err(DslExecError::Cancelled { step_index });
                }
                total_wait_ms = total_wait_ms.saturating_add(*duration_ms);
                StepOutcome::Waited {
                    duration_ms: *duration_ms,
                }
            }
        };

        traces.push(StepTrace {
            step_index,
            step: step.clone(),
            outcome,
        });
    }

    Ok(ExecutionReport {
        steps_executed: traces.len(),
        total_wait_ms,
        traces,
    })
}

fn normalize_cancel_step(err: DslExecError, step_index: usize) -> DslExecError {
    match err {
        DslExecError::Cancelled { .. } => DslExecError::Cancelled { step_index },
        other => other,
    }
}

/// 可中斷睡眠輔助函式，供真實 runtime 實作 `DslRuntime::wait_ms` 時使用：
/// 每 `<= 10ms` 輪詢一次 `is_cancelled()`，確保 `wait` 期間按下 `Esc` 也能遠低於 100ms 立即中止。
pub fn interruptible_sleep<F>(duration_ms: u64, is_cancelled: F) -> Result<(), DslExecError>
where
    F: Fn() -> bool,
{
    if is_cancelled() {
        return Err(DslExecError::Cancelled { step_index: 0 });
    }
    if duration_ms == 0 {
        return Ok(());
    }

    let deadline = Instant::now() + Duration::from_millis(duration_ms);
    let slice = Duration::from_millis(INTERRUPTIBLE_SLEEP_SLICE_MS);

    loop {
        if is_cancelled() {
            return Err(DslExecError::Cancelled { step_index: 0 });
        }
        let now = Instant::now();
        if now >= deadline {
            return Ok(());
        }
        let remaining = deadline.saturating_duration_since(now);
        thread::sleep(remaining.min(slice));
    }
}
