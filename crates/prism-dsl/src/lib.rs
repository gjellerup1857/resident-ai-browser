//! `prism-dsl`: Browser Action & Policy DSL parser, AST static safety verifier,
//! and bounded sandbox interpreter.
//!
//! Grammar contract: `contracts/dsl/browser_action_dsl.ebnf`

pub mod ast;
pub mod error;
pub mod interpreter;
mod lexer;
pub mod parser;
pub mod verifier;

pub use ast::{
    ActCommand, PolicyBlock, Program, ReadMode, RepeatBodyStmt, RepeatStmt, ScrollDirection,
    Statement, TargetRef,
};
pub use error::{DslError, DslExecError, GuardBlockReason, Span};
pub use interpreter::{
    execute_plan, execute_plan_with_config, interruptible_sleep, ActStepOutcome, DslRuntime,
    ExecConfig, ExecutionReport, ReadStepOutcome, StepOutcome, StepTrace,
    DEFAULT_REPEATED_NOOP_ABORT_THRESHOLD,
};
pub use parser::parse_dsl;
pub use verifier::{
    parse_and_verify, verify_dsl, AllowedOrigin, PlanStep, VerifiedPlan, VerifyConfig,
    DEFAULT_MAX_STEPS, DEFAULT_MAX_TOTAL_WAIT_MS, DEFAULT_MAX_WAIT_MS, EXPERT_MAX_STEPS_CEILING,
    HARD_MAX_TOTAL_WAIT_MS, HARD_MAX_WAIT_MS, MAX_REPEAT_COUNT, MIN_REPEAT_COUNT,
};

pub fn crate_name() -> &'static str {
    "prism-dsl"
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_sanity() {
        assert_eq!(crate_name(), "prism-dsl");
    }
}
