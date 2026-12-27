use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use prism_dsl::{
    execute_plan, execute_plan_with_config, interruptible_sleep, parse_and_verify, parse_dsl,
    verify_dsl, ActCommand, ActStepOutcome, DslError, DslExecError, DslRuntime, ExecConfig,
    GuardBlockReason, PlanStep, ReadMode, ReadStepOutcome, ScrollDirection, Statement, StepOutcome,
    TargetRef, VerifyConfig, DEFAULT_MAX_STEPS, DEFAULT_REPEATED_NOOP_ABORT_THRESHOLD,
    EXPERT_MAX_STEPS_CEILING,
};

#[derive(Default)]
struct MockRuntime {
    events: Vec<String>,
    cancelled: Arc<AtomicBool>,
    cancel_after_acts: Option<usize>,
    act_count: usize,
    noop_pattern: Vec<bool>,
    block_on_node: Option<(u32, GuardBlockReason)>,
    real_sleep: bool,
}

impl MockRuntime {
    fn new() -> Self {
        Self::default()
    }
}

impl DslRuntime for MockRuntime {
    fn use_target(&mut self, target: &TargetRef) -> Result<(), DslExecError> {
        self.events.push(format!("use:{target:?}"));
        Ok(())
    }

    fn read(&mut self, mode: ReadMode) -> Result<ReadStepOutcome, DslExecError> {
        self.events.push(format!("read:{mode:?}"));
        Ok(ReadStepOutcome {
            axtree_rev: Some(1),
            content: Some("ok".to_owned()),
        })
    }

    fn act(&mut self, command: &ActCommand) -> Result<ActStepOutcome, DslExecError> {
        if let Some((blocked_id, reason)) = self.block_on_node {
            let matches = match command {
                ActCommand::Click { node_id }
                | ActCommand::Type { node_id, .. }
                | ActCommand::Select { node_id, .. } => *node_id == blocked_id,
                _ => false,
            };
            if matches {
                return Err(DslExecError::GuardBlocked {
                    reason,
                    detail: format!("blocked node #{blocked_id}"),
                });
            }
        }

        let idx = self.act_count;
        self.act_count += 1;
        self.events.push(format!("act:{command:?}"));

        if let Some(limit) = self.cancel_after_acts {
            if self.act_count >= limit {
                self.cancelled.store(true, Ordering::SeqCst);
            }
        }

        let is_noop = self.noop_pattern.get(idx).copied().unwrap_or(false);
        if is_noop {
            Ok(ActStepOutcome::noop("DOM unchanged"))
        } else {
            Ok(ActStepOutcome::effective(Some((idx + 2) as u64)))
        }
    }

    fn wait_ms(&mut self, duration_ms: u64) -> Result<(), DslExecError> {
        self.events.push(format!("wait:{duration_ms}"));
        if self.real_sleep {
            let cancelled = Arc::clone(&self.cancelled);
            interruptible_sleep(duration_ms, move || cancelled.load(Ordering::SeqCst))?;
        }
        Ok(())
    }

    fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::SeqCst)
    }
}

// ============================================================================
// 1. EBNF Lexer & Parser Tests
// ============================================================================

#[test]
fn parse_and_flatten_full_valid_program() {
    let script = r#"
        (* EBNF block comment (* nested comment *) still inside comment *)
        // Single-line comment with keywords: while loop for
        policy {
            allow_origins: ["https://example.com", "http://127.0.0.1:8080"];
            max_steps: 15;
        }

        use @active_tab;
        navigate "https://example.com/search?q=prism#top";
        read reader;
        use @sidepanel;
        read axtree;
        use "tab-42";
        type #2 "hello \"world\"\nwhile loop for // (* keep *)";
        select #3 "TW";
        scroll down 500;
        scroll up 300;
        press "Enter";
        repeat 2 {
            click #1;
            wait 200 ms;
        }
    "#;

    let program = parse_dsl(script).expect("valid EBNF script must parse");
    assert_eq!(
        program.policy.allow_origins,
        vec![
            "https://example.com".to_owned(),
            "http://127.0.0.1:8080".to_owned()
        ]
    );
    assert_eq!(program.policy.max_steps, Some(15));
    assert_eq!(program.statements.len(), 12);

    // Verify escaped string content preserved
    match &program.statements[6] {
        Statement::Act {
            action: ActCommand::Type { node_id, text },
            ..
        } => {
            assert_eq!(*node_id, 2);
            assert_eq!(text, "hello \"world\"\nwhile loop for // (* keep *)");
        }
        other => panic!("unexpected statement: {other:?}"),
    }

    // Verify flattening: 11 non-repeat statements + 2 * 2 repeat statements = 15 steps
    let plan = verify_dsl(&program, &VerifyConfig::default()).expect("plan must verify");
    assert_eq!(plan.total_steps(), 15);
    assert_eq!(plan.effective_max_steps(), 15);
    assert_eq!(plan.total_wait_ms(), 400);

    assert_eq!(
        plan.steps()[0],
        PlanStep::Use {
            target: TargetRef::ActiveTab,
            span: plan.steps()[0].span(),
        }
    );
    assert!(matches!(
        &plan.steps()[1],
        PlanStep::Act {
            command: ActCommand::Navigate { url },
            ..
        } if url == "https://example.com/search?q=prism#top"
    ));
    assert!(matches!(
        &plan.steps()[8],
        PlanStep::Act {
            command: ActCommand::Scroll {
                direction: ScrollDirection::Down,
                amount: 500
            },
            ..
        }
    ));
    assert!(matches!(
        &plan.steps()[9],
        PlanStep::Act {
            command: ActCommand::Scroll {
                direction: ScrollDirection::Up,
                amount: 300
            },
            ..
        }
    ));
    assert!(matches!(
        &plan.steps()[11],
        PlanStep::Act {
            command: ActCommand::Click { node_id: 1 },
            ..
        }
    ));
    assert!(matches!(
        &plan.steps()[12],
        PlanStep::Wait {
            duration_ms: 200,
            ..
        }
    ));
    assert!(matches!(
        &plan.steps()[13],
        PlanStep::Act {
            command: ActCommand::Click { node_id: 1 },
            ..
        }
    ));
    assert!(matches!(
        &plan.steps()[14],
        PlanStep::Wait {
            duration_ms: 200,
            ..
        }
    ));
}

#[test]
fn parse_allows_empty_origin_list_and_optional_max_steps() {
    let script = r#"
        policy {
            allow_origins: [];
        }
        read axtree;
        click #1;
    "#;

    let plan = parse_and_verify(script, &VerifyConfig::default()).expect("must succeed");
    assert!(plan.allowed_origins().is_empty());
    assert_eq!(plan.effective_max_steps(), usize::from(DEFAULT_MAX_STEPS));
    assert_eq!(plan.total_steps(), 2);
}

#[test]
fn syntax_errors_report_exact_line_and_col() {
    // Missing semicolon after click #1 on line 3
    let missing_semi = "policy { allow_origins: []; }\nuse @active_tab;\nclick #1\nread axtree;";
    let err = parse_dsl(missing_semi).unwrap_err();
    assert_eq!(
        err,
        DslError::UnexpectedToken {
            expected: "';'".to_owned(),
            found: "'read'".to_owned(),
            line: 4,
            col: 1,
        }
    );

    // Unescaped newline in string on line 2, col 15
    let unescaped_nl = "policy { allow_origins: []; }\ntype #1 \"hello\nworld\";";
    let err = parse_dsl(unescaped_nl).unwrap_err();
    assert_eq!(err, DslError::UnescapedNewlineInString { line: 2, col: 15 });

    // Invalid escape sequence
    let bad_escape = "policy { allow_origins: []; }\ntype #1 \"bad\\q\";";
    let err = parse_dsl(bad_escape).unwrap_err();
    assert_eq!(
        err,
        DslError::InvalidEscapeSequence {
            escape: 'q',
            line: 2,
            col: 14,
        }
    );

    // Unterminated string
    let unterminated_str = "policy { allow_origins: []; }\npress \"Enter";
    let err = parse_dsl(unterminated_str).unwrap_err();
    assert_eq!(err, DslError::UnterminatedString { line: 2, col: 7 });

    // Unterminated block comment
    let unterminated_comment = "(* comment\nnever closed\npolicy { allow_origins: []; }";
    let err = parse_dsl(unterminated_comment).unwrap_err();
    assert_eq!(err, DslError::UnterminatedComment { line: 1, col: 1 });

    // Unknown target alias
    let bad_alias = "policy { allow_origins: []; }\nuse @devtools;";
    let err = parse_dsl(bad_alias).unwrap_err();
    assert_eq!(
        err,
        DslError::InvalidTargetAlias {
            alias: "devtools".to_owned(),
            line: 2,
            col: 5,
        }
    );

    // Space after '#' in node id
    let bad_node_id = "policy { allow_origins: []; }\nclick # 1;";
    let err = parse_dsl(bad_node_id).unwrap_err();
    assert_eq!(err, DslError::InvalidNodeIdSyntax { line: 2, col: 7 });

    // Attempt to inject unknown policy mutation field must fail parsing
    let policy_mutation_attempt = r#"
        policy {
            allow_origins: [];
            disable_guard: true;
        }
    "#;
    assert!(matches!(
        parse_dsl(policy_mutation_attempt),
        Err(DslError::UnexpectedToken { .. })
    ));
}

#[test]
fn unbounded_loop_keywords_are_explicitly_forbidden() {
    for kw in ["while", "loop", "for"] {
        let script = format!("policy {{ allow_origins: []; }}\n{kw} 1 {{ click #1; }}");
        let err = parse_dsl(&script).unwrap_err();
        assert_eq!(
            err,
            DslError::UnboundedLoopForbidden {
                keyword: kw.to_owned(),
                line: 2,
                col: 1,
            }
        );

        let inside_repeat =
            format!("policy {{ allow_origins: []; }}\nrepeat 2 {{\n  {kw} {{}}\n}}");
        let err = parse_dsl(&inside_repeat).unwrap_err();
        assert_eq!(
            err,
            DslError::UnboundedLoopForbidden {
                keyword: kw.to_owned(),
                line: 3,
                col: 3,
            }
        );
    }
}

#[test]
fn nested_repeat_and_non_action_statements_in_repeat_are_rejected() {
    let nested = r#"
        policy { allow_origins: []; }
        repeat 2 {
            repeat 2 {
                click #1;
            }
        }
    "#;
    assert!(matches!(
        parse_dsl(nested),
        Err(DslError::NestedRepeatForbidden { line: 4, .. })
    ));

    let use_in_repeat = r#"
        policy { allow_origins: []; }
        repeat 2 {
            use @sidepanel;
        }
    "#;
    assert!(matches!(
        parse_dsl(use_in_repeat),
        Err(DslError::InvalidRepeatStatement { .. })
    ));

    let read_in_repeat = r#"
        policy { allow_origins: []; }
        repeat 2 {
            read axtree;
        }
    "#;
    assert!(matches!(
        parse_dsl(read_in_repeat),
        Err(DslError::InvalidRepeatStatement { .. })
    ));
}

// ============================================================================
// 2. AST Static Safety Verifier Tests
// ============================================================================

#[test]
fn repeat_count_enforces_strict_1_to_5_range() {
    let zero_script = r#"
        policy { allow_origins: []; }
        repeat 0 { click #1; }
    "#;
    assert!(matches!(
        parse_and_verify(zero_script, &VerifyConfig::default()),
        Err(DslError::RepeatOutOfRange {
            count: 0,
            min: 1,
            max: 5,
            ..
        })
    ));

    let six_script = r#"
        policy { allow_origins: []; }
        repeat 6 { click #1; }
    "#;
    assert!(matches!(
        parse_and_verify(six_script, &VerifyConfig::default()),
        Err(DslError::RepeatOutOfRange {
            count: 6,
            min: 1,
            max: 5,
            ..
        })
    ));

    let one_script = r#"
        policy { allow_origins: []; }
        repeat 1 { click #1; }
    "#;
    let plan_one = parse_and_verify(one_script, &VerifyConfig::default()).unwrap();
    assert_eq!(plan_one.total_steps(), 1);

    let five_script = r#"
        policy { allow_origins: []; }
        repeat 5 { click #1; }
    "#;
    let plan_five = parse_and_verify(five_script, &VerifyConfig::default()).unwrap();
    assert_eq!(plan_five.total_steps(), 5);
}

#[test]
fn flattened_step_budget_rejects_overflow_and_respects_min_formula() {
    // 5 * 4 = 20 flattened steps > default ceiling 15
    let twenty_step_script = r#"
        policy {
            allow_origins: [];
            max_steps: 50;
        }
        repeat 5 {
            click #1;
            wait 100 ms;
            click #2;
            click #3;
        }
    "#;

    let err = parse_and_verify(twenty_step_script, &VerifyConfig::default()).unwrap_err();
    assert_eq!(
        err,
        DslError::StepBudgetExceeded {
            total_steps: 20,
            max_steps: 15,
        }
    );

    // Expert mode (ceiling=100, caller_max_steps=80) permits 20 steps because effective = min(50, 80, 100) = 50
    let expert_plan = parse_and_verify(
        twenty_step_script,
        &VerifyConfig::expert_mode(80, EXPERT_MAX_STEPS_CEILING),
    )
    .expect("expert mode should allow 20 steps within ceiling 100");
    assert_eq!(expert_plan.total_steps(), 20);
    assert_eq!(expert_plan.effective_max_steps(), 50);

    // Caller max steps tightens budget below policy and ceiling
    let err =
        parse_and_verify(twenty_step_script, &VerifyConfig::expert_mode(19, 100)).unwrap_err();
    assert_eq!(
        err,
        DslError::StepBudgetExceeded {
            total_steps: 20,
            max_steps: 19,
        }
    );

    // Policy max_steps tightens budget below caller and ceiling
    let tight_policy = r#"
        policy {
            allow_origins: [];
            max_steps: 3;
        }
        click #1;
        click #2;
        click #3;
        click #4;
    "#;
    let err = parse_and_verify(tight_policy, &VerifyConfig::default()).unwrap_err();
    assert_eq!(
        err,
        DslError::StepBudgetExceeded {
            total_steps: 4,
            max_steps: 3,
        }
    );

    // Ceiling > 100 is strictly rejected (hard invariant)
    assert!(matches!(
        parse_and_verify(twenty_step_script, &VerifyConfig::expert_mode(100, 101)),
        Err(DslError::InvalidMaxSteps { value: 101, .. })
    ));

    // Zero caller_max_steps or policy max_steps is rejected
    assert!(matches!(
        parse_and_verify(tight_policy, &VerifyConfig::with_caller_max_steps(0)),
        Err(DslError::InvalidMaxSteps { value: 0, .. })
    ));
}

#[test]
fn node_id_zero_and_excessive_wait_durations_are_rejected() {
    let zero_node = r#"
        policy { allow_origins: []; }
        click #0;
    "#;
    assert!(matches!(
        parse_and_verify(zero_node, &VerifyConfig::default()),
        Err(DslError::InvalidNodeId { node_id: 0, .. })
    ));

    let single_wait_dos = r#"
        policy { allow_origins: []; }
        wait 60000 ms;
    "#;
    assert!(matches!(
        parse_and_verify(single_wait_dos, &VerifyConfig::default()),
        Err(DslError::WaitDurationExceeded {
            duration_ms: 60000,
            ..
        })
    ));

    // Each wait is 8000ms (<= 10000ms), but repeated 5 times = 40000ms > 30000ms total limit
    let cumulative_wait_dos = r#"
        policy { allow_origins: []; }
        repeat 5 {
            wait 8000 ms;
        }
    "#;
    assert!(matches!(
        parse_and_verify(cumulative_wait_dos, &VerifyConfig::default()),
        Err(DslError::TotalWaitDurationExceeded {
            total_wait_ms: 32000,
            max_total_ms: 30000,
        })
    ));
}

#[test]
fn navigate_origin_bypass_attacks_are_strictly_blocked() {
    let valid_cases = [
        (
            "https://allowed.com",
            "https://allowed.com/dashboard?tab=1#sec",
        ),
        ("https://allowed.com", "https://allowed.com:443/path"),
        ("https://allowed.com:443", "https://allowed.com/path"),
        ("https://allowed.com", "https://ALLOWED.COM/path"),
        ("http://127.0.0.1:8080", "http://127.0.0.1:8080/health"),
        ("http://[::1]:8080", "http://[::1]:8080/api"),
    ];

    for (origin, target) in valid_cases {
        let script = format!("policy {{ allow_origins: [\"{origin}\"]; }}\nnavigate \"{target}\";");
        parse_and_verify(&script, &VerifyConfig::default())
            .unwrap_or_else(|e| panic!("expected '{target}' to match '{origin}', got {e:?}"));
    }

    // 1. Userinfo injection attacks
    for attack in [
        "https://evil.com@allowed.com/",
        "https://allowed.com@evil.com/",
        "https://user:pass@allowed.com/login",
        "https://@allowed.com/secret",
        "https://allowed.com:443@evil.com/",
    ] {
        let script = format!(
            "policy {{ allow_origins: [\"https://allowed.com\"]; }}\nnavigate \"{attack}\";"
        );
        let err = parse_and_verify(&script, &VerifyConfig::default()).unwrap_err();
        assert!(
            matches!(err, DslError::UserInfoForbidden { .. }),
            "expected UserInfoForbidden for '{attack}', got {err:?}"
        );
    }

    // 2. Subdomain, suffix, scheme downgrade, and port spoofing attacks
    for attack in [
        "https://allowed.com.evil.com/",
        "https://evil-allowed.com/",
        "https://sub.allowed.com/",
        "https://allowed.com./",
        "http://allowed.com/",
        "https://allowed.com:8443/",
    ] {
        let script = format!(
            "policy {{ allow_origins: [\"https://allowed.com\"]; }}\nnavigate \"{attack}\";"
        );
        let err = parse_and_verify(&script, &VerifyConfig::default()).unwrap_err();
        assert!(
            matches!(err, DslError::NavigateOriginNotAllowed { .. }),
            "expected NavigateOriginNotAllowed for '{attack}', got {err:?}"
        );
    }

    // 3. Dangerous non-http(s) schemes
    for attack in [
        "javascript:alert(1)",
        "javascript:fetch('https://allowed.com')",
        "file:///etc/passwd",
        "data:text/html,<script>alert(1)</script>",
        "ftp://allowed.com/file",
        "chrome://settings",
        "about:blank",
    ] {
        let script = format!(
            "policy {{ allow_origins: [\"https://allowed.com\"]; }}\nnavigate \"{attack}\";"
        );
        let err = parse_and_verify(&script, &VerifyConfig::default()).unwrap_err();
        assert!(
            matches!(err, DslError::DisallowedScheme { .. }),
            "expected DisallowedScheme for '{attack}', got {err:?}"
        );
    }

    // 4. Parser differential / backslash / missing `://` / whitespace tricks
    for attack in [
        r"https://evil.com\@allowed.com/",
        r"https:/\allowed.com/",
        "https:allowed.com",
        "https:@allowed.com",
        " https://allowed.com/",
        "https://allowed.com/\t",
    ] {
        let escaped = attack.replace('\\', "\\\\").replace('\t', "\\t");
        let script = format!(
            "policy {{ allow_origins: [\"https://allowed.com\"]; }}\nnavigate \"{escaped}\";"
        );
        let err = parse_and_verify(&script, &VerifyConfig::default()).unwrap_err();
        assert!(
            matches!(
                err,
                DslError::InvalidNavigateUrl { .. } | DslError::UserInfoForbidden { .. }
            ),
            "expected URL rejection for '{attack}', got {err:?}"
        );
    }

    // 5. Navigate forbidden when allow_origins is empty
    let empty_allowlist = r#"
        policy { allow_origins: []; }
        navigate "https://allowed.com";
    "#;
    assert!(matches!(
        parse_and_verify(empty_allowlist, &VerifyConfig::default()),
        Err(DslError::NavigateOriginNotAllowed { .. })
    ));

    // 6. Malformed policy allow_origins entries are rejected
    for bad_origin in [
        "https://allowed.com/admin",
        "https://allowed.com?a=1",
        "https://user@allowed.com",
        "javascript:void(0)",
        "file:///etc/passwd",
        r"https://evil.com\@allowed.com",
    ] {
        let escaped = bad_origin.replace('\\', "\\\\");
        let script = format!("policy {{ allow_origins: [\"{escaped}\"]; }}");
        assert!(
            matches!(
                parse_and_verify(&script, &VerifyConfig::default()),
                Err(DslError::InvalidAllowedOrigin { .. })
            ),
            "expected InvalidAllowedOrigin for '{bad_origin}'"
        );
    }
}

// ============================================================================
// 3. Bounded Sandbox Interpreter Tests
// ============================================================================

#[test]
fn interpreter_executes_plan_in_order_and_produces_traces() {
    let script = r#"
        policy {
            allow_origins: ["https://example.com"];
        }
        use @active_tab;
        navigate "https://example.com/shop";
        read axtree;
        repeat 2 {
            click #5;
            wait 150 ms;
        }
    "#;
    let plan = parse_and_verify(script, &VerifyConfig::default()).unwrap();
    let mut rt = MockRuntime::new();

    let report = execute_plan(&plan, &mut rt).expect("execution must succeed");
    assert_eq!(report.steps_executed, 7);
    assert_eq!(report.total_wait_ms, 300);
    assert_eq!(report.traces.len(), 7);
    assert!(matches!(
        report.traces[0].outcome,
        StepOutcome::TargetSwitched
    ));
    assert!(matches!(report.traces[2].outcome, StepOutcome::Read(_)));
    assert!(matches!(
        report.traces[4].outcome,
        StepOutcome::Waited { duration_ms: 150 }
    ));
    assert_eq!(rt.act_count, 3);
}

#[test]
fn cancellation_aborts_immediately_before_next_step() {
    let script = r#"
        policy { allow_origins: []; }
        click #1;
        click #2;
        click #3;
        click #4;
    "#;
    let plan = parse_and_verify(script, &VerifyConfig::default()).unwrap();
    let mut rt = MockRuntime::new();
    // Simulate Esc pressed right after step 2 (index 1) completes
    rt.cancel_after_acts = Some(2);

    let err = execute_plan(&plan, &mut rt).unwrap_err();
    assert_eq!(err, DslExecError::Cancelled { step_index: 2 });
    assert_eq!(rt.act_count, 2, "must not execute steps after cancellation");
}

#[test]
fn interruptible_wait_honors_100ms_esc_takeover_budget() {
    let script = r#"
        policy { allow_origins: []; }
        click #1;
        wait 5000 ms;
        click #2;
    "#;
    let plan = parse_and_verify(script, &VerifyConfig::default()).unwrap();
    let mut rt = MockRuntime::new();
    rt.real_sleep = true;

    let cancel_handle = Arc::clone(&rt.cancelled);
    let trigger = thread::spawn(move || {
        thread::sleep(Duration::from_millis(20));
        cancel_handle.store(true, Ordering::SeqCst);
    });

    let started = Instant::now();
    let err = execute_plan(&plan, &mut rt).unwrap_err();
    let elapsed = started.elapsed();
    trigger.join().unwrap();

    assert_eq!(err, DslExecError::Cancelled { step_index: 1 });
    assert_eq!(rt.act_count, 1, "click #2 must never execute after Esc");
    assert!(
        elapsed < Duration::from_millis(100),
        "Esc takeover exceeded 100ms budget: {elapsed:?}"
    );
}

#[test]
fn repeated_noop_threshold_aborts_after_three_even_with_interleaved_waits() {
    let script = r#"
        policy { allow_origins: []; }
        repeat 5 {
            click #1;
            wait 100 ms;
        }
    "#;
    let plan = parse_and_verify(script, &VerifyConfig::default()).unwrap();
    let mut rt = MockRuntime::new();
    rt.noop_pattern = vec![true, true, true, true, true];

    let err = execute_plan(&plan, &mut rt).unwrap_err();
    assert_eq!(
        err,
        DslExecError::RepeatedNoopAbort {
            consecutive_noops: DEFAULT_REPEATED_NOOP_ABORT_THRESHOLD,
            threshold: DEFAULT_REPEATED_NOOP_ABORT_THRESHOLD,
            step_index: 4, // step 0: click(noop1), 1: wait, 2: click(noop2), 3: wait, 4: click(noop3)
        }
    );
    assert_eq!(rt.act_count, 3);
}

#[test]
fn effective_action_resets_consecutive_noop_counter() {
    let script = r#"
        policy { allow_origins: []; }
        click #1;
        click #1;
        click #2;
        click #1;
        click #1;
    "#;
    let plan = parse_and_verify(script, &VerifyConfig::default()).unwrap();
    let mut rt = MockRuntime::new();
    // 2 noops, 1 effective (resets), 2 noops -> should finish cleanly
    rt.noop_pattern = vec![true, true, false, true, true];

    let report = execute_plan_with_config(
        &plan,
        &mut rt,
        &ExecConfig {
            repeated_noop_abort_threshold: 3,
        },
    )
    .expect("effective action should reset consecutive noop counter");
    assert_eq!(report.steps_executed, 5);
}

#[test]
fn red_tier_guard_rejection_stops_execution_immediately() {
    let script = r#"
        policy { allow_origins: []; }
        click #1;
        click #99;
        click #2;
    "#;
    let plan = parse_and_verify(script, &VerifyConfig::default()).unwrap();
    let mut rt = MockRuntime::new();
    rt.block_on_node = Some((99, GuardBlockReason::UserRejectedRedAction));

    let err = execute_plan(&plan, &mut rt).unwrap_err();
    assert_eq!(
        err,
        DslExecError::GuardBlocked {
            reason: GuardBlockReason::UserRejectedRedAction,
            detail: "blocked node #99".to_owned(),
        }
    );
    assert_eq!(
        rt.act_count, 1,
        "step after red-tier rejection must never execute"
    );
}

#[test]
fn empty_program_empty_repeat_and_unicode_column_tracking() {
    // Policy-only program (0 statements) is valid per EBNF
    let policy_only = "policy { allow_origins: []; }";
    let plan = parse_and_verify(policy_only, &VerifyConfig::default()).unwrap();
    assert_eq!(plan.total_steps(), 0);
    let mut rt = MockRuntime::new();
    let report = execute_plan(&plan, &mut rt).unwrap();
    assert_eq!(report.steps_executed, 0);

    // Pre-cancelled runtime must still return Cancelled even for 0-step plans
    rt.cancelled.store(true, Ordering::SeqCst);
    assert_eq!(
        execute_plan(&plan, &mut rt).unwrap_err(),
        DslExecError::Cancelled { step_index: 0 }
    );

    // Empty repeat body is valid EBNF (0 flattened steps)
    let empty_repeat = "policy { allow_origins: []; }\nrepeat 3 {}";
    let plan = parse_and_verify(empty_repeat, &VerifyConfig::default()).unwrap();
    assert_eq!(plan.total_steps(), 0);

    // Unicode characters before an error report exact char-based column:
    // t(1)y(2)p(3)e(4) (5)#(6)1(7) (8)"(9)中(10)文(11)"(12) (13)!(14)
    let unicode_err = "policy { allow_origins: []; }\ntype #1 \"中文\" !";
    let err = parse_dsl(unicode_err).unwrap_err();
    assert_eq!(
        err,
        DslError::UnexpectedChar {
            ch: '!',
            line: 2,
            col: 14,
        }
    );
}

#[test]
fn trailing_comma_negative_integer_overflow_and_oversized_source_rejected() {
    // Trailing comma forbidden by strict EBNF string_list
    let trailing_comma = r#"policy { allow_origins: ["https://example.com",]; }"#;
    assert!(matches!(
        parse_dsl(trailing_comma),
        Err(DslError::UnexpectedToken { .. })
    ));

    // Negative integer rejected
    let negative_scroll = "policy { allow_origins: []; }\nscroll down -100;";
    assert!(matches!(
        parse_dsl(negative_scroll),
        Err(DslError::UnexpectedChar { ch: '-', .. })
    ));

    // Integer overflow rejected cleanly without panic
    let overflow = "policy { allow_origins: []; }\nwait 99999999999999999999999999 ms;";
    assert!(matches!(
        parse_dsl(overflow),
        Err(DslError::IntegerOverflow { .. })
    ));

    // Oversized source rejected
    let huge = format!("policy {{ allow_origins: []; }}\n{}", " ".repeat(70 * 1024));
    assert!(matches!(
        parse_dsl(&huge),
        Err(DslError::SourceTooLarge { .. })
    ));
}

#[test]
fn repeat_body_navigations_and_node_ids_are_statically_verified() {
    let evil_in_repeat = r#"
        policy { allow_origins: ["https://allowed.com"]; }
        repeat 2 {
            navigate "https://allowed.com.evil.com/phish";
        }
    "#;
    assert!(matches!(
        parse_and_verify(evil_in_repeat, &VerifyConfig::default()),
        Err(DslError::NavigateOriginNotAllowed { .. })
    ));

    let zero_node_in_repeat = r#"
        policy { allow_origins: []; }
        repeat 2 {
            click #0;
        }
    "#;
    assert!(matches!(
        parse_and_verify(zero_node_in_repeat, &VerifyConfig::default()),
        Err(DslError::InvalidNodeId { node_id: 0, .. })
    ));
}

#[test]
fn zero_ai_and_taint_guard_errors_propagate_without_continuing() {
    let script = r#"
        policy { allow_origins: []; }
        click #10;
        click #20;
    "#;
    let plan = parse_and_verify(script, &VerifyConfig::default()).unwrap();
    let mut rt = MockRuntime::new();
    rt.block_on_node = Some((10, GuardBlockReason::ZeroAiDomain));

    let err = execute_plan(&plan, &mut rt).unwrap_err();
    assert!(matches!(
        err,
        DslExecError::GuardBlocked {
            reason: GuardBlockReason::ZeroAiDomain,
            ..
        }
    ));
    assert_eq!(rt.act_count, 0);
}
