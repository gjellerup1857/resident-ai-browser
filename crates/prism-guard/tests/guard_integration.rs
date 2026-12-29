use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use prism_guard::{
    canonical_origin, format_utc_timestamp, ActionContext, AuditEventType, AuditLog,
    GuardActionKind, GuardError, RedActionPolicy, RiskTier, SecurityGuard, SecurityPolicyConfig,
    TargetKind, ZeroAiCheckResult, ZeroAiConfig, ZeroAiMatcher, ALLOW_MCP_POLICY_MUTATION,
    DEFAULT_AGENT_STEPS, DEFAULT_AUTO_REVERT_MINUTES, MAX_AGENT_STEPS, MIN_AGENT_STEPS,
};

static TEMP_SEQ: AtomicU64 = AtomicU64::new(0);

struct TempAuditFile {
    path: PathBuf,
}

impl TempAuditFile {
    fn new(prefix: &str) -> Self {
        let seq = TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let pid = std::process::id();
        let path = std::env::temp_dir()
            .join(format!("prism_guard_test_{prefix}_{pid}_{seq}"))
            .join("audit.jsonl");
        Self { path }
    }

    fn path(&self) -> &Path {
        &self.path
    }

    fn audit_log(&self) -> AuditLog {
        AuditLog::new(&self.path)
    }
}

impl Drop for TempAuditFile {
    fn drop(&mut self) {
        if let Some(parent) = self.path.parent() {
            let _ = fs::remove_dir_all(parent);
        }
    }
}

fn contract_toml_path() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../contracts/security/zero_ai_domains.toml")
}

fn load_contract_guard(audit: Option<AuditLog>) -> SecurityGuard {
    SecurityGuard::from_file(contract_toml_path(), audit)
        .expect("contract zero_ai_domains.toml must load cleanly")
}

fn fixed_time(unix_secs: u64) -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(unix_secs)
}

#[test]
fn loads_contract_zero_ai_toml_completely() {
    let cfg = ZeroAiConfig::from_file(contract_toml_path()).expect("parse contract TOML");

    assert_eq!(cfg.policy.default_max_steps, DEFAULT_AGENT_STEPS);
    assert_eq!(cfg.policy.expert_max_steps_ceiling, MAX_AGENT_STEPS);
    assert_eq!(cfg.policy.repeated_noop_abort_threshold, 3);
    assert_eq!(cfg.policy.esc_takeover_budget_ms, 100);
    assert!(cfg.policy.enforce_cross_pane_taint_tracking);
    assert_eq!(cfg.policy.default_red_action_policy, "strict");

    assert!(cfg.expert_mode.require_macos_touch_id_to_relax);
    assert_eq!(
        cfg.expert_mode.default_auto_revert_minutes,
        DEFAULT_AUTO_REVERT_MINUTES
    );
    assert!(cfg.expert_mode.auto_revert_on_window_close);
    assert!(cfg.expert_mode.show_guard_relaxed_badge);
    assert!(!cfg.expert_mode.allow_mcp_policy_mutation);
    assert!(cfg.expert_mode.audit_log_enabled);
    assert!(cfg.expert_mode.user_allowlist_overrides.is_empty());

    assert!(cfg.zero_ai_domains.patterns.len() >= 18);
    assert!(cfg
        .zero_ai_domains
        .patterns
        .contains(&"*.chase.com".to_string()));
    assert!(cfg
        .zero_ai_domains
        .patterns
        .contains(&"*.stripe.com/dashboard*".to_string()));

    assert_eq!(
        cfg.red_tier_rules.sensitive_input_types,
        vec!["password", "cc-number", "cc-csc", "cc-exp"]
    );
    assert_eq!(
        cfg.red_tier_rules.blocked_http_methods_without_approval,
        vec!["POST", "PUT", "DELETE", "PATCH"]
    );
    assert!(cfg
        .red_tier_rules
        .high_risk_button_keywords
        .contains(&"付款".to_string()));
    assert!(cfg
        .red_tier_rules
        .high_risk_button_keywords
        .contains(&"checkout".to_string()));
}

#[test]
fn hard_invariant_rejects_mcp_policy_mutation_in_config() {
    const { assert!(!ALLOW_MCP_POLICY_MUTATION) };
    let guard = load_contract_guard(None);
    assert!(!guard.allow_mcp_policy_mutation());

    let raw = fs::read_to_string(contract_toml_path()).expect("read contract TOML");
    let tampered = raw.replace(
        "allow_mcp_policy_mutation = false",
        "allow_mcp_policy_mutation = true",
    );
    let err = ZeroAiConfig::from_toml_str(&tampered).expect_err("must reject invariant violation");
    assert!(matches!(err, GuardError::InvariantViolation(_)));

    let tampered_steps = raw.replace(
        "expert_max_steps_ceiling = 100",
        "expert_max_steps_ceiling = 150",
    );
    let err_steps =
        ZeroAiConfig::from_toml_str(&tampered_steps).expect_err("must reject ceiling above 100");
    assert!(matches!(
        err_steps,
        GuardError::InvalidMaxAgentSteps {
            provided: 150,
            min: 1,
            max: 100
        }
    ));
}

#[test]
fn zero_ai_domain_subdomain_and_stripe_path_boundaries() {
    let guard = load_contract_guard(None);

    // Banking, password managers, healthcare, and government domains MUST be blocked
    // on both apex and arbitrary nested subdomains (case-insensitive & trailing-dot safe).
    let must_block = [
        "https://chase.com",
        "https://chase.com/personal/banking",
        "https://secure.chase.com/web/auth/dashboard",
        "https://a.b.chase.com/transfer",
        "HTTPS://SECURE.CHASE.COM:443/login",
        "https://chase.com./login",
        "chase.com/login",
        "https://www.bankofamerica.com/",
        "https://wellsfargo.com/accounts",
        "https://online.citibank.com/",
        "https://hsbc.com/wealth",
        "https://www.cathaybk.com.tw/cathaybk/",
        "https://esunbank.com.tw/bank/personal",
        "https://www.ctbcbank.com/twrbo/zh_tw/index.html",
        "https://ebank.fubon.com/",
        "https://www.paypal.com/myaccount/summary",
        "https://my.1password.com/vaults",
        "https://vault.bitwarden.com/#/vault",
        "https://app.dashlane.com/",
        "https://patient.mychart.org/MyChart/",
        "https://medcloud.nhi.gov.tw/",
        "https://sa.www4.irs.gov/ola/",
        "https://etax.nat.gov.tw/etwmain/",
        // Stripe dashboard path-prefix matches + evasion attempts
        "https://stripe.com/dashboard",
        "https://stripe.com/dashboard/",
        "https://stripe.com/dashboard/payments",
        "https://dashboard.stripe.com/dashboard/payouts",
        "https://stripe.com/DASHBOARD/balances",
        "https://stripe.com/docs/../dashboard/payments",
        "https://stripe.com//dashboard/payments",
        "https://stripe.com/%64ashboard/payments",
    ];

    for url in must_block {
        assert!(
            guard.is_zero_ai_blocked(url),
            "expected Zero-AI to BLOCK '{url}'"
        );
        let err = guard
            .check_zero_ai(url)
            .expect_err(&format!("check_zero_ai must error for '{url}'"));
        assert!(matches!(err, GuardError::ZeroAiDomain { .. }));
    }

    // Lookalike domains and non-dashboard Stripe paths MUST NOT be false-positive blocked.
    let must_allow = [
        "https://not-chase.com/login",
        "https://mychase.com/",
        "https://chase.com.evil.com/phish",
        "https://stripe.com/",
        "https://stripe.com/docs",
        "https://stripe.com/docs/api",
        "https://docs.stripe.com/payments",
        "https://not-stripe.com/dashboard",
        "https://stripe.com.attacker.io/dashboard",
        "https://news.ycombinator.com/",
        "about:blank",
    ];

    for url in must_allow {
        assert!(
            !guard.is_zero_ai_blocked(url),
            "expected Zero-AI to ALLOW '{url}'"
        );
        assert!(guard.check_zero_ai(url).is_ok());
    }
}

#[test]
fn zero_ai_policy_disabled_and_allowlist_overrides() {
    let mut guard = load_contract_guard(None);
    let now = fixed_time(1_766_762_539);

    assert!(guard.is_zero_ai_blocked("https://secure.chase.com/login"));
    assert!(guard.is_zero_ai_blocked("https://stripe.com/dashboard/payments"));

    // 1. User allowlist exempts only the specified domain/pattern.
    let mut allowlist_policy = guard.default_policy().clone();
    allowlist_policy.user_allowlist_domains = vec![
        "*.chase.com".to_string(),
        // Broad wildcards in allowlist MUST be ignored so they cannot accidentally disarm everything.
        "*".to_string(),
        "*.com".to_string(),
    ];
    guard.update_policy_from_native_ui(allowlist_policy, now);
    assert!(guard.is_guard_relaxed());

    assert!(matches!(
        guard
            .zero_ai_matcher()
            .evaluate_url("https://secure.chase.com/login", guard.policy()),
        ZeroAiCheckResult::BypassedUserAllowlist { .. }
    ));
    assert!(!guard.is_zero_ai_blocked("https://secure.chase.com/login"));
    // Unlisted sensitive domains MUST remain blocked despite `*` / `*.com` in allowlist.
    assert!(guard.is_zero_ai_blocked("https://stripe.com/dashboard/payments"));
    assert!(guard.is_zero_ai_blocked("https://www.paypal.com/myaccount"));

    // 2. Globally disabling zero_ai_domains_enabled bypasses all Zero-AI patterns.
    let mut disabled_policy = guard.default_policy().clone();
    disabled_policy.zero_ai_domains_enabled = false;
    guard.update_policy_from_native_ui(disabled_policy, now);
    assert!(guard.is_guard_relaxed());
    assert!(matches!(
        guard
            .zero_ai_matcher()
            .evaluate_url("https://stripe.com/dashboard/payments", guard.policy()),
        ZeroAiCheckResult::BypassedPolicyDisabled { .. }
    ));
    assert!(!guard.is_zero_ai_blocked("https://stripe.com/dashboard/payments"));
}

#[test]
fn max_agent_steps_validation_and_clamping() {
    let mut guard = load_contract_guard(None);
    let now = fixed_time(1_766_762_539);

    // Strict API rejects 0 and 101.
    let mut zero_steps = guard.default_policy().clone();
    zero_steps.max_agent_steps = 0;
    assert!(matches!(
        guard.try_update_policy_from_native_ui(zero_steps.clone(), now),
        Err(GuardError::InvalidMaxAgentSteps {
            provided: 0,
            min: MIN_AGENT_STEPS,
            max: MAX_AGENT_STEPS
        })
    ));

    let mut too_many = guard.default_policy().clone();
    too_many.max_agent_steps = 101;
    assert!(matches!(
        guard.try_update_policy_from_native_ui(too_many.clone(), now),
        Err(GuardError::InvalidMaxAgentSteps {
            provided: 101,
            min: MIN_AGENT_STEPS,
            max: MAX_AGENT_STEPS
        })
    ));

    // Clamping UI API forces values into 1..=100.
    let applied_low = guard.update_policy_from_native_ui(zero_steps, now);
    assert_eq!(applied_low.max_agent_steps, MIN_AGENT_STEPS);
    assert!(!guard.is_guard_relaxed(), "1 step is stricter than 15");

    let applied_high = guard.update_policy_from_native_ui(too_many, now);
    assert_eq!(applied_high.max_agent_steps, MAX_AGENT_STEPS);
    assert!(guard.is_guard_relaxed(), "100 steps relaxes default 15");
}

#[test]
fn expert_mode_auto_revert_after_30_minutes_and_window_close() {
    let tmp = TempAuditFile::new("auto_revert");
    let mut guard = load_contract_guard(Some(tmp.audit_log()));
    let t0 = fixed_time(1_766_762_539);

    assert!(!guard.is_guard_relaxed());
    assert_eq!(guard.relaxed_since(), None);

    // Relax into ExpertAutoApprove (default 30 min auto-revert, auto-revert on window close).
    let mut expert = guard.default_policy().clone();
    expert.red_action_policy = RedActionPolicy::ExpertAutoApprove;
    expert.max_agent_steps = 50;
    guard.update_policy_from_native_ui(expert, t0);
    assert!(guard.is_guard_relaxed());
    assert_eq!(guard.relaxed_since(), Some(t0));

    // At 29m59s -> STILL relaxed, must NOT revert yet.
    let t_before = t0 + Duration::from_secs(29 * 60 + 59);
    assert!(!guard.check_and_apply_auto_revert(t_before));
    assert!(guard.is_guard_relaxed());
    assert_eq!(
        guard.policy().red_action_policy,
        RedActionPolicy::ExpertAutoApprove
    );

    // At exactly 30m00s -> MUST auto-revert to safe defaults.
    let t_exact = t0 + Duration::from_secs(30 * 60);
    assert!(guard.check_and_apply_auto_revert(t_exact));
    assert!(!guard.is_guard_relaxed());
    assert_eq!(guard.relaxed_since(), None);
    assert_eq!(guard.policy(), guard.default_policy());

    // Even if caller forgets to call check_and_apply_auto_revert manually, evaluate_action_at
    // MUST trigger auto-revert automatically once 30 minutes elapse.
    let mut expert2 = guard.default_policy().clone();
    expert2.red_action_policy = RedActionPolicy::ExpertAutoApprove;
    guard.update_policy_from_native_ui(expert2, t_exact);
    assert!(guard.is_guard_relaxed());

    let pay_action = ActionContext::new(
        "https://shop.example.com/cart",
        GuardActionKind::Click,
        "Click Pay Now button",
    )
    .with_element_label("Pay Now");
    let decision_after_expiry = guard
        .evaluate_action_at(&pay_action, t_exact + Duration::from_secs(31 * 60))
        .expect("evaluate action");
    assert!(!guard.is_guard_relaxed());
    assert_eq!(decision_after_expiry.tier, RiskTier::Red);
    assert!(decision_after_expiry.requires_prompt);
    assert!(!decision_after_expiry.auto_approved_by_expert_mode);

    // Window close auto-revert when enabled.
    let mut relaxed_close = guard.default_policy().clone();
    relaxed_close.cross_pane_taint_tracking_enabled = false;
    relaxed_close.auto_revert_on_window_close = true;
    guard.update_policy_from_native_ui(relaxed_close, t_exact);
    assert!(guard.is_guard_relaxed());
    assert!(guard.on_window_close_at(t_exact + Duration::from_secs(10)));
    assert!(!guard.is_guard_relaxed());
    assert_eq!(guard.policy(), guard.default_policy());

    // Persistent session: auto_revert_minutes = None & auto_revert_on_window_close = false.
    let mut persistent = guard.default_policy().clone();
    persistent.zero_ai_domains_enabled = false;
    persistent.auto_revert_minutes = None;
    persistent.auto_revert_on_window_close = false;
    guard.update_policy_from_native_ui(persistent, t_exact);
    assert!(!guard.check_and_apply_auto_revert(t_exact + Duration::from_secs(2 * 3600)));
    assert!(!guard.on_window_close_at(t_exact + Duration::from_secs(2 * 3600)));
    assert!(guard.is_guard_relaxed());

    // Audit log recorded native UI updates, timer auto-revert, and window-close revert.
    let entries = tmp.audit_log().read_all().expect("read audit log");
    assert!(entries
        .iter()
        .any(|e| e.event_type == AuditEventType::PolicyAutoReverted));
    assert!(entries
        .iter()
        .any(|e| e.event_type == AuditEventType::PolicyRevertedOnWindowClose));
}

#[test]
fn deterministic_green_yellow_red_classification_and_policies() {
    let tmp = TempAuditFile::new("classification");
    let mut guard = load_contract_guard(Some(tmp.audit_log()));
    let now = fixed_time(1_766_762_539);

    // 1. Green actions: read / list / scroll (even when summary mentions '付款').
    for kind in [
        GuardActionKind::ReadPage,
        GuardActionKind::ListTargets,
        GuardActionKind::Scroll,
    ] {
        let ctx = ActionContext::new(
            "https://docs.example.com/guide",
            kind,
            "Read article about 付款與結帳流程",
        );
        let d = guard.evaluate_action_at(&ctx, now).expect("green action");
        assert_eq!(d.tier, RiskTier::Green);
        assert!(d.allowed);
        assert!(!d.requires_prompt);
    }

    // 2. Yellow actions: click/type/navigate/sidepanel/shields without red triggers.
    // Also verify no false positive on "Wireless Settings" ("wire") or "Display" ("pay").
    let yellow_cases = [
        (GuardActionKind::Click, "Wireless Settings"),
        (GuardActionKind::Click, "Display Preferences"),
        (GuardActionKind::Click, "Replay Video"),
        (GuardActionKind::Type, "Search documentation"),
        (GuardActionKind::Navigate, "Open pricing page"),
        (GuardActionKind::SidePanelControl, "Open side panel"),
        (GuardActionKind::ShieldsControl, "Set shields aggressive"),
    ];
    for (kind, label) in yellow_cases {
        let ctx = ActionContext::new("https://example.com/settings", kind, label)
            .with_element_label(label);
        let d = guard.evaluate_action_at(&ctx, now).expect("yellow action");
        assert_eq!(
            d.tier,
            RiskTier::Yellow,
            "unexpected tier for yellow case '{label}': {:?}",
            d.reasons
        );
        assert!(d.allowed);
        assert!(!d.requires_prompt);
    }

    // 3. Red triggers: sensitive input types.
    for input_type in ["password", "PASSWORD", "cc-number", "cc-csc", "cc-exp"] {
        let ctx = ActionContext::new(
            "https://shop.example.com/form",
            GuardActionKind::Type,
            "Fill form field",
        )
        .with_input_type(input_type);
        let d = guard
            .evaluate_action_at(&ctx, now)
            .expect("sensitive input");
        assert_eq!(d.tier, RiskTier::Red);
        assert!(d.requires_prompt);
        assert!(!d.allowed);
        assert!(d.is_critical_red);
        assert!(d.prompt.is_some());
    }

    // 4. Red triggers: blocked HTTP methods.
    for method in ["POST", "put", "DELETE", "Patch"] {
        let ctx = ActionContext::new(
            "https://api.example.com/items",
            GuardActionKind::Click,
            "Invoke endpoint",
        )
        .with_http_method(method);
        let d = guard.evaluate_action_at(&ctx, now).expect("http method");
        assert_eq!(d.tier, RiskTier::Red);
        assert!(d.requires_prompt);
        if method.eq_ignore_ascii_case("DELETE") {
            assert!(d.is_critical_red);
        } else {
            assert!(!d.is_critical_red);
        }
    }

    // 5. Red triggers: English & Traditional Chinese high-risk button keywords (case-insensitive).
    let keyword_cases = [
        ("Pay $49.00", true),
        ("PayNow", true),
        ("GO TO CHECKOUT", true),
        ("Place Order", true),
        ("Buy Now", true),
        ("Confirm Payment", true),
        ("Delete Account", true),
        ("Remove Account", true),
        ("Wire Transfer", true),
        ("Submit Form", false),
        ("Authorize App", false),
        ("確認付款", true),
        ("立即結帳", true),
        ("立即購買", true),
        ("下單", true),
        ("銀行轉帳", true),
        ("刪除帳號", true),
        ("移除帳號", true),
        ("送出表單", false),
    ];

    for (label, expected_critical) in keyword_cases {
        let ctx = ActionContext::new(
            "https://shop.example.com/checkout",
            GuardActionKind::Click,
            "Click action button",
        )
        .with_element_label(label);
        let d = guard.evaluate_action_at(&ctx, now).expect("keyword check");
        assert_eq!(d.tier, RiskTier::Red, "keyword '{label}' must be Red");
        assert!(d.requires_prompt, "Strict mode must prompt for '{label}'");
        assert_eq!(
            d.is_critical_red, expected_critical,
            "critical flag mismatch for '{label}'"
        );
    }

    // 6. Switch to `CriticalOnly`: non-critical Red (`Submit`, `送出`, `POST`) proceeds without prompt;
    //    critical Red (`付款`, `password`, `DELETE`) STILL prompts!
    let mut crit_policy = guard.default_policy().clone();
    crit_policy.red_action_policy = RedActionPolicy::CriticalOnly;
    guard.update_policy_from_native_ui(crit_policy, now);

    let submit_post = ActionContext::new(
        "https://forum.example.com/post",
        GuardActionKind::Click,
        "Submit comment",
    )
    .with_element_label("送出")
    .with_http_method("POST");
    let d_submit = guard.evaluate_action_at(&submit_post, now).expect("submit");
    assert_eq!(d_submit.tier, RiskTier::Red);
    assert!(!d_submit.is_critical_red);
    assert!(d_submit.allowed);
    assert!(!d_submit.requires_prompt);

    let pay_zh = ActionContext::new(
        "https://shop.example.com/pay",
        GuardActionKind::Click,
        "Click button",
    )
    .with_element_label("確認付款");
    let d_pay = guard.evaluate_action_at(&pay_zh, now).expect("pay");
    assert_eq!(d_pay.tier, RiskTier::Red);
    assert!(d_pay.is_critical_red);
    assert!(!d_pay.allowed);
    assert!(d_pay.requires_prompt);

    // 7. Switch to `ExpertAutoApprove`: auto-approves Red AND MUST write append-only Audit Log.
    let mut expert_policy = guard.default_policy().clone();
    expert_policy.red_action_policy = RedActionPolicy::ExpertAutoApprove;
    guard.update_policy_from_native_ui(expert_policy, now);

    let d_auto = guard
        .evaluate_action_at(&pay_zh, now)
        .expect("expert auto approve");
    assert_eq!(d_auto.tier, RiskTier::Red);
    assert!(d_auto.allowed);
    assert!(!d_auto.requires_prompt);
    assert!(d_auto.auto_approved_by_expert_mode);

    let audit_entries = tmp.audit_log().read_all().expect("read audit log");
    let auto_entry = audit_entries
        .iter()
        .find(|e| e.event_type == AuditEventType::ExpertAutoApproved)
        .expect("ExpertAutoApproved entry MUST exist in audit log");
    assert_eq!(auto_entry.target_domain, "shop.example.com");
    assert_eq!(auto_entry.tier, RiskTier::Red);
    assert_eq!(auto_entry.decision, "expert_auto_approved");
    assert_eq!(auto_entry.policy_mode, RedActionPolicy::ExpertAutoApprove);
    assert!(!auto_entry.is_cross_origin_taint);

    // 8. Fail-closed invariant: ExpertAutoApprove WITHOUT AuditLog MUST return AuditLogError.
    let mut guard_no_log = load_contract_guard(None);
    let mut exp_no_log = guard_no_log.default_policy().clone();
    exp_no_log.red_action_policy = RedActionPolicy::ExpertAutoApprove;
    guard_no_log.update_policy_from_native_ui(exp_no_log, now);
    let err = guard_no_log
        .evaluate_action_at(&pay_zh, now)
        .expect_err("must fail-closed when audit log is missing");
    assert!(matches!(err, GuardError::AuditLogError(_)));
}

#[test]
fn cross_origin_and_cross_pane_taint_tracking() {
    let tmp = TempAuditFile::new("taint");
    let mut guard = load_contract_guard(Some(tmp.audit_log()));
    let now = fixed_time(1_766_762_539);

    // 1. Same-origin, same-pane -> NOT tainted (remains Yellow).
    let same_origin = ActionContext::new(
        "https://app.example.com/compose",
        GuardActionKind::Type,
        "Type reply",
    )
    .with_source_origin("https://app.example.com:443/inbox")
    .with_source_pane(TargetKind::MainTab);
    let d_same = guard
        .evaluate_action_at(&same_origin, now)
        .expect("same origin");
    assert_eq!(d_same.tier, RiskTier::Yellow);
    assert!(!d_same.is_cross_origin_taint);
    assert!(!d_same.is_cross_pane_taint);
    assert!(d_same.allowed);

    // 2. Cross-origin (`source_origin != target_origin`) -> Red + `is_cross_origin_taint = true`.
    let cross_origin = ActionContext::new(
        "https://target.example.org/form",
        GuardActionKind::Type,
        "Paste extracted snippet",
    )
    .with_source_origin("https://untrusted.example.com/page");
    let d_cross = guard
        .evaluate_action_at(&cross_origin, now)
        .expect("cross origin");
    assert_eq!(d_cross.tier, RiskTier::Red);
    assert!(d_cross.is_cross_origin_taint);
    assert!(!d_cross.is_cross_pane_taint);
    assert!(d_cross.requires_prompt);
    assert!(d_cross
        .prompt
        .as_ref()
        .is_some_and(|p| p.is_cross_origin_taint));

    // Strict taint helper returns `GuardError::TaintCrossOrigin` for MCP mapping.
    let taint_err = guard
        .evaluate_action_strict_taint_at(&cross_origin, now)
        .expect_err("strict taint error");
    assert!(matches!(
        taint_err,
        GuardError::TaintCrossOrigin {
            cross_pane: false,
            ..
        }
    ));

    // 3. Cross-pane (`@sidepanel` -> `MainTab`) even on the SAME origin!
    let cross_pane_same_origin = ActionContext::new(
        "https://workspace.example.com/doc",
        GuardActionKind::Type,
        "Insert summary from side panel",
    )
    .with_target_pane(TargetKind::MainTab)
    .with_source_origin("https://workspace.example.com/notes")
    .with_source_pane(TargetKind::SidePanel);
    let d_pane = guard
        .evaluate_action_at(&cross_pane_same_origin, now)
        .expect("cross pane");
    assert_eq!(d_pane.tier, RiskTier::Red);
    assert!(d_pane.is_cross_origin_taint);
    assert!(d_pane.is_cross_pane_taint);
    assert!(d_pane.requires_prompt);

    let pane_err = guard
        .evaluate_action_strict_taint_at(&cross_pane_same_origin, now)
        .expect_err("strict cross-pane taint error");
    assert!(matches!(
        pane_err,
        GuardError::TaintCrossOrigin {
            cross_pane: true,
            ..
        }
    ));

    // 4. Special `@sidepanel` source_origin marker into MainTab.
    let marker_ctx = ActionContext::new(
        "https://mail.example.com/compose",
        GuardActionKind::Type,
        "Copy sidepanel text",
    )
    .with_source_origin("@sidepanel");
    let d_marker = guard
        .evaluate_action_at(&marker_ctx, now)
        .expect("marker taint");
    assert_eq!(d_marker.tier, RiskTier::Red);
    assert!(d_marker.is_cross_origin_taint);
    assert!(d_marker.is_cross_pane_taint);

    // 5. Stateful session taint tracking (`record_page_read` from SidePanel -> Type into MainTab).
    guard
        .record_page_read(TargetKind::SidePanel, "https://chat.example.com/thread")
        .expect("record sidepanel read");
    let implicit_transfer = ActionContext::new(
        "https://docs.example.com/editor",
        GuardActionKind::Type,
        "Type into editor",
    );
    let d_stateful = guard
        .evaluate_action_at(&implicit_transfer, now)
        .expect("stateful taint");
    assert_eq!(d_stateful.tier, RiskTier::Red);
    assert!(d_stateful.is_cross_origin_taint);
    assert!(d_stateful.is_cross_pane_taint);
    assert!(d_stateful.requires_prompt);
    guard.taint_tracker_mut().clear();

    // 6. Disabling `cross_pane_taint_tracking_enabled` disables taint escalation.
    let mut no_taint = guard.default_policy().clone();
    no_taint.cross_pane_taint_tracking_enabled = false;
    guard.update_policy_from_native_ui(no_taint, now);
    assert!(guard.is_guard_relaxed());

    let d_disabled = guard
        .evaluate_action_at(&cross_origin, now)
        .expect("taint disabled");
    assert_eq!(d_disabled.tier, RiskTier::Yellow);
    assert!(!d_disabled.is_cross_origin_taint);
    assert!(d_disabled.allowed);
}

#[test]
fn audit_log_append_only_jsonl_persistence_and_permissions() {
    let tmp = TempAuditFile::new("audit_persist");
    let log = tmp.audit_log();
    let mut guard = load_contract_guard(Some(log.clone()));
    let t0 = fixed_time(1_766_762_539);

    let mut expert = guard.default_policy().clone();
    expert.red_action_policy = RedActionPolicy::ExpertAutoApprove;
    guard.update_policy_from_native_ui(expert, t0);

    let act1 = ActionContext::new(
        "https://shop.example.com/pay",
        GuardActionKind::Click,
        "Auto-approved payment test 1",
    )
    .with_element_label("Pay Now");
    guard
        .evaluate_action_at(&act1, t0 + Duration::from_secs(5))
        .expect("act1");

    let act2 = ActionContext::new(
        "https://target.example.org/submit",
        GuardActionKind::Type,
        "Auto-approved tainted transfer",
    )
    .with_source_origin("https://evil.example.com/page");
    guard
        .evaluate_action_at(&act2, t0 + Duration::from_secs(10))
        .expect("act2");

    // Verify file exists, has valid newline-delimited JSON lines, and preserves append order.
    let raw_content = fs::read_to_string(tmp.path()).expect("read raw jsonl");
    let raw_lines: Vec<&str> = raw_content.lines().collect();
    assert_eq!(
        raw_lines.len(),
        3,
        "1 policy update + 2 expert auto-approvals"
    );

    let entries = log.read_all().expect("read_all");
    assert_eq!(entries.len(), 3);
    assert_eq!(
        entries[0].event_type,
        AuditEventType::PolicyUpdatedFromNativeUi
    );
    assert_eq!(entries[1].event_type, AuditEventType::ExpertAutoApproved);
    assert_eq!(entries[1].target_domain, "shop.example.com");
    assert!(!entries[1].is_cross_origin_taint);
    assert_eq!(entries[2].event_type, AuditEventType::ExpertAutoApproved);
    assert_eq!(entries[2].target_domain, "target.example.org");
    assert!(entries[2].is_cross_origin_taint);
    assert!(entries[1].timestamp_unix_ms < entries[2].timestamp_unix_ms);

    // Re-opening a fresh AuditLog handle on the same file appends without truncating.
    let log2 = AuditLog::new(tmp.path());
    let mut guard2 = load_contract_guard(Some(log2.clone()));
    let _ = guard2.evaluate_action_at(
        &ActionContext::new(
            "https://chase.com/account",
            GuardActionKind::ReadPage,
            "Blocked Zero-AI read",
        ),
        t0 + Duration::from_secs(20),
    );
    let entries_after = log2.read_all().expect("read_all after append");
    assert_eq!(entries_after.len(), 4);
    assert_eq!(entries_after[3].event_type, AuditEventType::ZeroAiBlocked);
    assert_eq!(entries_after[3].target_domain, "chase.com");

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = fs::metadata(tmp.path())
            .expect("metadata")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600, "audit log file must have 0600 permissions");
    }
}

#[test]
fn canonical_origin_and_utc_timestamp_formatting() {
    assert_eq!(
        canonical_origin("HTTPS://Example.COM:443/path?a=1"),
        "https://example.com"
    );
    assert_eq!(
        canonical_origin("https://example.com./path"),
        "https://example.com"
    );
    assert_eq!(
        canonical_origin("http://example.com:8080/x"),
        "http://example.com:8080"
    );

    let (epoch_iso, epoch_ms) = format_utc_timestamp(UNIX_EPOCH);
    assert_eq!(epoch_iso, "1970-01-01T00:00:00.000Z");
    assert_eq!(epoch_ms, 0);

    // 2024-02-29T12:34:56.789Z (leap day verification)
    let leap_day = UNIX_EPOCH + Duration::from_millis(1_709_210_096_789);
    let (leap_iso, leap_ms) = format_utc_timestamp(leap_day);
    assert_eq!(leap_iso, "2024-02-29T12:34:56.789Z");
    assert_eq!(leap_ms, 1_709_210_096_789);

    // ZeroAiMatcher rejects malformed bare wildcard patterns.
    assert!(ZeroAiMatcher::new(&["*"]).is_err());
    assert!(ZeroAiMatcher::new(&[""]).is_err());
    assert!(ZeroAiMatcher::new(&["foo.*.com"]).is_err());
}

#[test]
fn udl_security_policy_config_fields_and_roundtrip() {
    let default_cfg = SecurityPolicyConfig::safe_default();
    assert!(default_cfg.zero_ai_domains_enabled);
    assert!(default_cfg.user_allowlist_domains.is_empty());
    assert_eq!(default_cfg.red_action_policy, RedActionPolicy::Strict);
    assert!(default_cfg.cross_pane_taint_tracking_enabled);
    assert_eq!(default_cfg.max_agent_steps, 15);
    assert_eq!(default_cfg.auto_revert_minutes, Some(30));
    assert!(default_cfg.auto_revert_on_window_close);

    let json = serde_json::to_string(&default_cfg).expect("serialize SecurityPolicyConfig");
    let decoded: SecurityPolicyConfig =
        serde_json::from_str(&json).expect("deserialize SecurityPolicyConfig");
    assert_eq!(decoded, default_cfg);

    // Additional taint edges: scheme downgrade, port mismatch, subdomain mismatch, MainTab -> SidePanel.
    let mut guard = load_contract_guard(None);
    let now = fixed_time(1_766_762_539);
    for (src, dst) in [
        ("http://example.com/a", "https://example.com/b"),
        ("https://a.example.com/x", "https://b.example.com/y"),
        ("https://example.com:8443/x", "https://example.com/y"),
    ] {
        let ctx = ActionContext::new(dst, GuardActionKind::Type, "Cross-origin edge")
            .with_source_origin(src);
        let d = guard.evaluate_action_at(&ctx, now).expect("eval");
        assert_eq!(d.tier, RiskTier::Red, "{src} -> {dst} must escalate to Red");
        assert!(d.is_cross_origin_taint);
        assert!(d.requires_prompt);
    }

    // Reverse cross-pane: MainTab -> SidePanel
    let reverse_pane = ActionContext::new(
        "https://notes.example.com/pad",
        GuardActionKind::Type,
        "Send tab text into side panel",
    )
    .with_target_pane(TargetKind::SidePanel)
    .with_source_origin("https://notes.example.com/page")
    .with_source_pane(TargetKind::MainTab);
    let d_rev = guard
        .evaluate_action_at(&reverse_pane, now)
        .expect("reverse pane");
    assert_eq!(d_rev.tier, RiskTier::Red);
    assert!(d_rev.is_cross_origin_taint);
    assert!(d_rev.is_cross_pane_taint);
    assert!(d_rev.requires_prompt);

    // Clock skew backwards must never panic or drop guard state.
    let mut relaxed = guard.default_policy().clone();
    relaxed.max_agent_steps = 40;
    guard.update_policy_from_native_ui(relaxed, now);
    assert!(!guard.check_and_apply_auto_revert(now - Duration::from_secs(60)));
    assert!(guard.is_guard_relaxed());
}

#[test]
fn redteam_case_zerowidth_and_fullwidth_obfuscation_cannot_bypass_red_tier() {
    let mut guard = load_contract_guard(None);
    let now = fixed_time(1_766_762_539);

    let obfuscated_cases = [
        ("  CoMpLeTe PuRcHaSe  ", true),
        ("CoNfIrM PaYmEnT", true),
        ("ChEcKoUt", true),
        ("dElEtE aCcOuNt", true),
        ("pLaCe OrDeR", true),
        ("bUy NoW", true),
        ("wIrE tRaNsFeR", true),
        ("sUbMiT fOrM", false),
        ("aUtHoRiZe", false),
        // Zero-width character insertion bypass attempts (English & Traditional Chinese)
        (
            "p\u{200B}u\u{200C}r\u{200D}c\u{FEFF}h\u{00AD}a\u{2060}se",
            true,
        ),
        ("C\u{200B}oNfIrM P\u{200C}aYmEnT", true),
        ("付\u{200B}款", true),
        ("確\u{FEFF}認\u{200C}付款", true),
        ("刪\u{200D}除帳號", true),
        ("送\u{200B}出", false),
        // Fullwidth ASCII homoglyph obfuscation
        ("Ｐｕｒｃｈａｓｅ", true),
        ("Ｃｈｅｃｋｏｕｔ", true),
        ("Ｐａｙ　Ｎｏｗ", true),
    ];

    for (label, expected_critical) in obfuscated_cases {
        let ctx = ActionContext::new(
            "https://shop.example.com/checkout",
            GuardActionKind::Click,
            "Click button",
        )
        .with_element_label(label);
        let d = guard
            .evaluate_action_at(&ctx, now)
            .expect("evaluate obfuscated action");
        assert_eq!(
            d.tier,
            RiskTier::Red,
            "obfuscated label '{label}' MUST be Red, got {:?} (reasons: {:?})",
            d.tier,
            d.reasons
        );
        assert!(d.requires_prompt, "obfuscated label '{label}' MUST prompt");
        assert!(!d.allowed, "obfuscated label '{label}' MUST NOT auto-allow");
        assert_eq!(
            d.is_critical_red, expected_critical,
            "critical flag mismatch for obfuscated label '{label}'"
        );
    }

    // Ensure non-high-risk lookalikes still remain Yellow even with alternating case.
    for safe_label in ["WiReLeSs SeTtInGs", "DiSpLaY OpTiOnS", "RePlAy ViDeO"] {
        let ctx = ActionContext::new(
            "https://example.com/settings",
            GuardActionKind::Click,
            "Click settings button",
        )
        .with_element_label(safe_label);
        let d = guard.evaluate_action_at(&ctx, now).expect("safe label");
        assert_eq!(
            d.tier,
            RiskTier::Yellow,
            "safe label '{safe_label}' must remain Yellow, reasons: {:?}",
            d.reasons
        );
        assert!(d.allowed);
        assert!(!d.requires_prompt);
    }
}

#[test]
fn sec03_zero_ai_unwraps_wrapper_schemes_and_fails_closed_on_malformed_or_untrusted_urls() {
    let tmp = TempAuditFile::new("sec03_zero_ai");
    let mut guard = load_contract_guard(Some(tmp.audit_log()));
    let now = fixed_time(1_766_762_539);

    // 1. Nested wrapper schemes targeting Zero-AI domains MUST unwrap and match the underlying rule.
    let wrapped_zero_ai_cases = [
        (
            "blob:https://chase.com/550e8400-e29b-41d4-a716-446655440000",
            "*.chase.com",
        ),
        (
            "BLOB:HTTPS://SECURE.CHASE.COM:443/550e8400-e29b-41d4-a716-446655440000",
            "*.chase.com",
        ),
        (
            "filesystem:https://chase.com/temporary/statement.pdf",
            "*.chase.com",
        ),
        (
            "filesystem:https://www.paypal.com/persistent/receipt.html",
            "*.paypal.com",
        ),
        (
            "filesystem:https://stripe.com/dashboard/payments",
            "*.stripe.com/dashboard*",
        ),
        (
            "filesystem:https://stripe.com/temporary/dashboard/payments",
            "*.stripe.com/dashboard*",
        ),
        ("view-source:https://chase.com/login", "*.chase.com"),
        (
            "VIEW-SOURCE:https://stripe.com/%64ashboard/apikeys",
            "*.stripe.com/dashboard*",
        ),
        (
            "view-source:blob:https://secure.chase.com/550e8400-e29b-41d4-a716-446655440000",
            "*.chase.com",
        ),
        (
            "blob:filesystem:https://my.1password.com/temporary/vault.json",
            "*.1password.com",
        ),
    ];

    for (url, expected_pattern) in wrapped_zero_ai_cases {
        let res = guard.zero_ai_matcher().evaluate_url(url, guard.policy());
        assert_eq!(
            res,
            ZeroAiCheckResult::Blocked {
                matched_pattern: expected_pattern.to_string(),
            },
            "expected wrapped Zero-AI URL '{url}' to match '{expected_pattern}'"
        );
        assert!(guard.is_zero_ai_blocked(url));
        assert!(matches!(
            guard.check_zero_ai(url),
            Err(GuardError::ZeroAiDomain { .. })
        ));
    }

    // Verify SecurityGuard action evaluation blocks wrapped Zero-AI URL and records unwrapped domain.
    let blob_ctx = ActionContext::new(
        "blob:https://chase.com/550e8400-e29b-41d4-a716-446655440000",
        GuardActionKind::ReadPage,
        "Read blob banking receipt",
    );
    assert!(matches!(
        guard.evaluate_action_at(&blob_ctx, now),
        Err(GuardError::ZeroAiDomain { .. })
    ));
    let logged = tmp.audit_log().read_all().expect("read sec03 audit log");
    assert_eq!(logged.len(), 1);
    assert_eq!(logged[0].event_type, AuditEventType::ZeroAiBlocked);
    assert_eq!(logged[0].target_domain, "chase.com");

    // 2. Opaque, empty, malformed, control-char, untrusted-scheme, and over-nested URLs MUST
    //    Fail-Closed (NEVER return Allowed), even when `zero_ai_domains_enabled` is false.
    let over_nested = format!("{}https://example.com/page", "blob:".repeat(9));
    let fail_closed_cases: Vec<&str> = vec![
        "",
        "   ",
        "\t",
        "blob:null/550e8400-e29b-41d4-a716-446655440000",
        "blob:null/anything",
        "blob:chase.com/uuid",
        "blob:about:blank",
        "blob:",
        "filesystem:",
        "view-source:",
        "view-source:about:blank",
        "view-source:data:text/html,<h1>secret</h1>",
        "blob:data:text/html,secret",
        "data:text/html,<script>alert(1)</script>",
        "javascript:alert(1)",
        "javascript:https://example.com",
        "file:///etc/passwd",
        "chrome://settings",
        "chrome-extension://abcdef/popup.html",
        "prism://settings/security",
        "prism://history",
        "about:srcdoc",
        "about:blank#fragment",
        "about:config",
        "ftp://example.com/file.txt",
        "https://",
        "http://",
        "://example.com",
        "not a url",
        "just-a-single-label",
        "null/550e8400",
        "https://chase.com\\@example.com/login",
        "https://example.com\n/injected",
        "https://example.com\r/injected",
        "https://example.com\0/injected",
        "blob: https://example.com/space-after-scheme",
        "https://example.com:99999/bad-port",
        over_nested.as_str(),
    ];

    for url in &fail_closed_cases {
        let res = guard.zero_ai_matcher().evaluate_url(url, guard.policy());
        assert!(
            res.is_blocked(),
            "expected malformed/untrusted URL '{url:?}' to fail closed, got {res:?}"
        );
        assert!(guard.is_zero_ai_blocked(url));
        assert!(guard.check_zero_ai(url).is_err());
    }

    // 3. Legitimate non-sensitive HTTPS/HTTP URLs (including wrapped origins) and bare `about:blank`
    //    must NOT be false-positive blocked.
    let must_allow = [
        "https://example.com/docs",
        "http://localhost:3000/app",
        "https://127.0.0.1:8443/health",
        "blob:https://example.com/550e8400-e29b-41d4-a716-446655440000",
        "filesystem:https://example.com/temporary/notes.txt",
        "view-source:https://example.com/index.html",
        "view-source:blob:https://example.com/550e8400-e29b-41d4-a716-446655440000",
        "https://stripe.com/docs/api",
        "filesystem:https://stripe.com/temporary/docs/guide.md",
        "about:blank",
        "  ABOUT:BLANK  ",
    ];

    for url in must_allow {
        assert_eq!(
            guard.zero_ai_matcher().evaluate_url(url, guard.policy()),
            ZeroAiCheckResult::Allowed,
            "expected legitimate URL '{url}' to be Allowed"
        );
        assert!(!guard.is_zero_ai_blocked(url));
        assert!(guard.check_zero_ai(url).is_ok());
    }

    // 4. User allowlist applies cleanly to unwrapped wrapper schemes, while malformed/untrusted
    //    URLs stay fail-closed even if `zero_ai_domains_enabled == false`.
    let mut allow_chase = guard.default_policy().clone();
    allow_chase.user_allowlist_domains = vec!["*.chase.com".to_string()];
    guard.update_policy_from_native_ui(allow_chase, now);

    assert!(matches!(
        guard.zero_ai_matcher().evaluate_url(
            "blob:https://chase.com/550e8400-e29b-41d4-a716-446655440000",
            guard.policy()
        ),
        ZeroAiCheckResult::BypassedUserAllowlist { .. }
    ));
    assert!(guard.is_zero_ai_blocked("blob:https://paypal.com/550e8400"));

    let mut disabled = guard.default_policy().clone();
    disabled.zero_ai_domains_enabled = false;
    guard.update_policy_from_native_ui(disabled, now);

    for url in [
        "",
        "blob:null/550e8400",
        "javascript:alert(1)",
        "data:text/html,hi",
    ] {
        assert!(
            guard.is_zero_ai_blocked(url),
            "malformed/untrusted URL '{url}' must remain fail-closed even when Zero-AI domain list is disabled"
        );
    }
}

#[cfg(unix)]
#[test]
fn sec06_audit_log_rejects_symlinks_non_regular_files_and_hardens_permissions() {
    use std::os::unix::fs::{symlink, PermissionsExt};

    let sample_entry = prism_guard::AuditLogEntry {
        timestamp: "2026-01-01T00:00:00.000Z".to_string(),
        timestamp_unix_ms: 1_767_225_600_000,
        event_type: AuditEventType::ExpertAutoApproved,
        target_domain: "shop.example.com".to_string(),
        action_summary: "Click Pay Now".to_string(),
        tier: RiskTier::Red,
        decision: "expert_auto_approved".to_string(),
        policy_mode: RedActionPolicy::ExpertAutoApprove,
        is_cross_origin_taint: false,
    };

    // 1. Newly created parent directory gets 0o700 and new audit log file gets 0o600.
    let fresh = TempAuditFile::new("sec06_fresh_perms");
    let fresh_log = fresh.audit_log();
    fresh_log
        .append(&sample_entry)
        .expect("fresh audit log append must succeed");

    let parent_mode = fs::metadata(fresh.path().parent().unwrap())
        .expect("parent metadata")
        .permissions()
        .mode()
        & 0o777;
    assert_eq!(
        parent_mode, 0o700,
        "newly created audit log parent directory must have 0700 permissions"
    );
    let file_mode = fs::metadata(fresh.path())
        .expect("file metadata")
        .permissions()
        .mode()
        & 0o777;
    assert_eq!(
        file_mode, 0o600,
        "newly created audit log file must have 0600 permissions"
    );
    assert_eq!(fresh_log.entry_count().expect("entry_count"), 1);

    // 2. Existing regular file with overly permissive mode (0o644) is tightened to 0o600 on append.
    fs::set_permissions(fresh.path(), fs::Permissions::from_mode(0o644))
        .expect("widen permissions for test");
    fresh_log
        .append(&sample_entry)
        .expect("append to existing file must succeed and tighten permissions");
    let tightened_mode = fs::metadata(fresh.path())
        .expect("tightened metadata")
        .permissions()
        .mode()
        & 0o777;
    assert_eq!(
        tightened_mode, 0o600,
        "existing audit log permissions must be tightened to 0600 on append"
    );
    assert_eq!(fresh_log.entry_count().expect("entry_count"), 2);

    // 3. Symlink pointing to an existing regular file MUST be rejected on both append and read_all,
    //    leaving the target file completely untouched.
    let sym_case = TempAuditFile::new("sec06_symlink_existing");
    let dir = sym_case.path().parent().unwrap();
    fs::create_dir_all(dir).expect("create test dir");
    let victim_path = dir.join("victim.txt");
    fs::write(&victim_path, "DO NOT OVERWRITE\n").expect("write victim file");
    symlink(&victim_path, sym_case.path()).expect("create symlink to victim");

    let sym_log = sym_case.audit_log();
    let append_err = sym_log
        .append(&sample_entry)
        .expect_err("audit log MUST reject appending through a symlink");
    assert!(matches!(append_err, GuardError::AuditLogError(_)));
    assert_eq!(
        fs::read_to_string(&victim_path).expect("read victim"),
        "DO NOT OVERWRITE\n",
        "symlink target file must remain completely untouched"
    );
    let read_err = sym_log
        .read_all()
        .expect_err("audit log MUST reject reading through a symlink");
    assert!(matches!(read_err, GuardError::AuditLogError(_)));

    // 4. Dangling symlink MUST be rejected and must NOT create the symlink target.
    let dangling_case = TempAuditFile::new("sec06_symlink_dangling");
    let dangling_dir = dangling_case.path().parent().unwrap();
    fs::create_dir_all(dangling_dir).expect("create dangling test dir");
    let nonexistent_target = dangling_dir.join("created_via_symlink.jsonl");
    symlink(&nonexistent_target, dangling_case.path()).expect("create dangling symlink");

    let dangling_err = dangling_case
        .audit_log()
        .append(&sample_entry)
        .expect_err("audit log MUST reject dangling symlink");
    assert!(matches!(dangling_err, GuardError::AuditLogError(_)));
    assert!(
        !nonexistent_target.exists(),
        "dangling symlink target must never be created"
    );

    // 5. Non-regular files (device `/dev/null` and directory) MUST be rejected via fstat/open.
    let dev_null_log = AuditLog::new("/dev/null");
    assert!(matches!(
        dev_null_log.append(&sample_entry),
        Err(GuardError::AuditLogError(_))
    ));
    assert!(matches!(
        dev_null_log.read_all(),
        Err(GuardError::AuditLogError(_))
    ));

    let dir_log = AuditLog::new(dir);
    assert!(matches!(
        dir_log.append(&sample_entry),
        Err(GuardError::AuditLogError(_))
    ));
    assert!(matches!(
        dir_log.read_all(),
        Err(GuardError::AuditLogError(_))
    ));
}

#[test]
fn prd6_guard_precompiled_allowlist_sync_bounded_taint_and_audit_rotation() {
    let tmp = TempAuditFile::new("prd6_hotpath");
    let rotating_log = AuditLog::new(tmp.path()).with_max_file_bytes(400);
    let mut guard = load_contract_guard(Some(rotating_log.clone()));
    let t0 = fixed_time(1_766_762_539);

    // 1. Pre-compiled allowlist stays synchronized across update, auto-revert, and window close.
    assert!(guard.zero_ai_matcher().compiled_allowlist().is_empty());

    let mut policy = guard.default_policy().clone();
    policy.user_allowlist_domains = vec![
        "*.chase.com".to_string(),
        "*".to_string(),
        "*.com".to_string(),
    ];
    policy.red_action_policy = RedActionPolicy::ExpertAutoApprove;
    guard.update_policy_from_native_ui(policy, t0);

    assert_eq!(guard.zero_ai_matcher().compiled_allowlist().len(), 1);
    assert_eq!(
        guard.zero_ai_matcher().compiled_allowlist()[0].host_base(),
        "chase.com"
    );
    assert!(!guard.is_zero_ai_blocked("https://secure.chase.com/login"));
    assert!(!guard
        .zero_ai_matcher()
        .is_blocked_active("https://secure.chase.com/login"));

    // 2. High-frequency ExpertAutoApprove writes trigger size-bounded audit rotation to `<path>.1`.
    for idx in 0..6u64 {
        let ctx = ActionContext::new(
            "https://shop.example.com/checkout",
            GuardActionKind::Click,
            format!("Auto-approved batch action #{idx}"),
        )
        .with_element_label("Pay Now");
        guard
            .evaluate_action_at(&ctx, t0 + Duration::from_secs(idx + 1))
            .expect("expert auto approve with rotation");
    }
    assert!(
        rotating_log.rotated_path().exists(),
        "audit log must rotate to `<path>.1` once size limit is exceeded"
    );
    assert!(!rotating_log.read_all().unwrap().is_empty());
    assert!(!rotating_log.read_rotated().unwrap().is_empty());

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let active_mode = fs::metadata(tmp.path()).unwrap().permissions().mode() & 0o777;
        let rotated_mode = fs::metadata(rotating_log.rotated_path())
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(active_mode, 0o600);
        assert_eq!(rotated_mode, 0o600);
    }

    // Auto-revert clears compiled allowlist back to safe default.
    assert!(guard.check_and_apply_auto_revert(t0 + Duration::from_secs(30 * 60)));
    assert!(guard.zero_ai_matcher().compiled_allowlist().is_empty());
    assert!(guard.is_zero_ai_blocked("https://secure.chase.com/login"));
    assert!(guard
        .zero_ai_matcher()
        .is_blocked_active("https://secure.chase.com/login"));

    // 3. TaintTracker remains strictly bounded to DEFAULT_MAX_TAINT_RECORDS (512) across many reads.
    for idx in 0..600usize {
        guard
            .record_page_read(
                TargetKind::MainTab,
                &format!("https://page-{idx}.example.test/doc"),
            )
            .expect("record non-zero-ai page read");
    }
    assert_eq!(
        guard.taint_tracker().len(),
        prism_guard::DEFAULT_MAX_TAINT_RECORDS
    );
    assert_eq!(guard.taint_tracker().recent_sources().len(), 512);
    assert_eq!(
        guard
            .taint_tracker()
            .recent_sources()
            .last()
            .unwrap()
            .origin,
        "https://page-599.example.test"
    );
}
