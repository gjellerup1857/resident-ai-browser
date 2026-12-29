use std::path::Path;
use std::time::{Duration, SystemTime};

use crate::audit::{format_utc_timestamp, AuditEventType, AuditLog, AuditLogEntry};
use crate::config::ZeroAiConfig;
use crate::taint::TaintTracker;
use crate::types::{
    ActionContext, GuardDecision, GuardError, RedActionPolicy, RedActionPrompt, RiskTier,
    SecurityPolicyConfig, TargetKind, ALLOW_MCP_POLICY_MUTATION,
};
use crate::zero_ai::{extract_normalized_domain, ZeroAiCheckResult, ZeroAiMatcher};

/// Critical keywords that ALWAYS require confirmation under `RedActionPolicy::CriticalOnly`
/// (payments, checkout, transfers, account/data deletion).
const CRITICAL_KEYWORDS: &[&str] = &[
    "pay",
    "payment",
    "checkout",
    "place order",
    "purchase",
    "buy now",
    "confirm payment",
    "delete",
    "remove account",
    "transfer",
    "wire",
    "付款",
    "結帳",
    "確認付款",
    "立即購買",
    "下單",
    "轉帳",
    "刪除",
    "移除帳號",
];

#[derive(Debug, Clone)]
struct CompiledKeyword {
    raw: String,
    is_ascii: bool,
    lower: String,
    ascii_tokens: Vec<String>,
    is_critical: bool,
}

impl CompiledKeyword {
    fn compile(raw: &str) -> Option<Self> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return None;
        }
        let lower = trimmed.to_lowercase();
        let is_ascii = trimmed.is_ascii();
        let ascii_tokens = if is_ascii {
            tokenize_ascii_plain(trimmed)
        } else {
            Vec::new()
        };
        let is_critical = CRITICAL_KEYWORDS
            .iter()
            .any(|crit| crit.eq_ignore_ascii_case(&lower) || *crit == lower);
        Some(Self {
            raw: trimmed.to_string(),
            is_ascii,
            lower,
            ascii_tokens,
            is_critical,
        })
    }

    fn matches_text(
        &self,
        text_lower: &str,
        plain_tokens: &[String],
        camel_tokens: &[String],
    ) -> bool {
        if !self.is_ascii {
            return text_lower.contains(&self.lower);
        }
        if self.ascii_tokens.is_empty() {
            return false;
        }
        self.matches_token_stream(plain_tokens) || self.matches_token_stream(camel_tokens)
    }

    fn matches_token_stream(&self, text_tokens: &[String]) -> bool {
        if text_tokens.len() < self.ascii_tokens.len() {
            return false;
        }
        if self.ascii_tokens.len() == 1 {
            let kw = &self.ascii_tokens[0];
            return text_tokens.iter().any(|tok| ascii_token_matches(tok, kw));
        }
        // Multi-word phrase match (e.g. "place order", "buy now", "confirm payment").
        let n = self.ascii_tokens.len();
        for window in text_tokens.windows(n) {
            let all_match =
                window
                    .iter()
                    .zip(self.ascii_tokens.iter())
                    .enumerate()
                    .all(|(idx, (tok, kw))| {
                        if idx + 1 == n {
                            ascii_token_matches(tok, kw)
                        } else {
                            tok == kw
                        }
                    });
            if all_match {
                return true;
            }
        }
        false
    }
}

/// Deterministic Green/Yellow/Red Security Guard enforcing Zero-AI domains,
/// Red-tier rules, cross-origin/cross-pane Taint Tracking, Security Expert Mode
/// auto-revert, and append-only audit logging.
#[derive(Debug, Clone)]
pub struct SecurityGuard {
    config: ZeroAiConfig,
    zero_ai: ZeroAiMatcher,
    taint: TaintTracker,
    default_policy: SecurityPolicyConfig,
    active_policy: SecurityPolicyConfig,
    relaxed_since: Option<SystemTime>,
    audit_log: Option<AuditLog>,
    prompt_seq: u64,
    sensitive_input_types: Vec<String>,
    blocked_http_methods: Vec<String>,
    high_risk_keywords: Vec<CompiledKeyword>,
}

impl SecurityGuard {
    /// Builds a `SecurityGuard` from a validated `ZeroAiConfig` and optional append-only `AuditLog`.
    pub fn from_config(
        config: ZeroAiConfig,
        audit_log: Option<AuditLog>,
    ) -> Result<Self, GuardError> {
        config.validate_invariants()?;
        let default_policy = config.default_security_policy();
        let active_policy = default_policy.clone();
        let zero_ai = ZeroAiMatcher::with_policy(&config.zero_ai_domains.patterns, &active_policy)?;

        let sensitive_input_types = config
            .red_tier_rules
            .sensitive_input_types
            .iter()
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty())
            .collect();

        let blocked_http_methods = config
            .red_tier_rules
            .blocked_http_methods_without_approval
            .iter()
            .map(|s| s.trim().to_ascii_uppercase())
            .filter(|s| !s.is_empty())
            .collect();

        let high_risk_keywords = config
            .red_tier_rules
            .high_risk_button_keywords
            .iter()
            .filter_map(|kw| CompiledKeyword::compile(kw))
            .collect();

        Ok(Self {
            config,
            zero_ai,
            taint: TaintTracker::new(),
            default_policy,
            active_policy,
            relaxed_since: None,
            audit_log,
            prompt_seq: 0,
            sensitive_input_types,
            blocked_http_methods,
            high_risk_keywords,
        })
    }

    /// Loads `contracts/security/zero_ai_domains.toml` from disk and constructs `SecurityGuard`.
    pub fn from_file(
        config_path: impl AsRef<Path>,
        audit_log: Option<AuditLog>,
    ) -> Result<Self, GuardError> {
        let config = ZeroAiConfig::from_file(config_path)?;
        Self::from_config(config, audit_log)
    }

    /// Parses a `zero_ai_domains.toml` string and constructs `SecurityGuard`.
    pub fn from_toml_str(toml_str: &str, audit_log: Option<AuditLog>) -> Result<Self, GuardError> {
        let config = ZeroAiConfig::from_toml_str(toml_str)?;
        Self::from_config(config, audit_log)
    }

    /// Hard non-negotiable invariant: ALWAYS returns `false`.
    /// MCP tools, DSL scripts, and webpage JS may never mutate security policies.
    pub const fn allow_mcp_policy_mutation(&self) -> bool {
        ALLOW_MCP_POLICY_MUTATION
    }

    /// Returns the loaded contract configuration.
    pub fn config(&self) -> &ZeroAiConfig {
        &self.config
    }

    /// Returns the active security policy.
    pub fn policy(&self) -> &SecurityPolicyConfig {
        &self.active_policy
    }

    /// Returns the safe default security policy derived from the contract TOML.
    pub fn default_policy(&self) -> &SecurityPolicyConfig {
        &self.default_policy
    }

    /// Returns the Zero-AI domain matcher.
    pub fn zero_ai_matcher(&self) -> &ZeroAiMatcher {
        &self.zero_ai
    }

    /// Returns a read-only reference to the `TaintTracker`.
    pub fn taint_tracker(&self) -> &TaintTracker {
        &self.taint
    }

    /// Returns a mutable reference to the `TaintTracker`.
    pub fn taint_tracker_mut(&mut self) -> &mut TaintTracker {
        &mut self.taint
    }

    /// Returns the configured append-only `AuditLog`, if any.
    pub fn audit_log(&self) -> Option<&AuditLog> {
        self.audit_log.as_ref()
    }

    /// Attaches an append-only `AuditLog` handle.
    pub fn set_audit_log(&mut self, audit_log: AuditLog) {
        self.audit_log = Some(audit_log);
    }

    /// Returns the timestamp when the guard was relaxed from safe defaults, if currently relaxed.
    pub fn relaxed_since(&self) -> Option<SystemTime> {
        self.relaxed_since
    }

    /// Returns `true` whenever the active policy deviates from safe defaults in a weaker direction
    /// (drives the persistent `GUARD RELAXED` badge in native macOS UI).
    pub fn is_guard_relaxed(&self) -> bool {
        !self.active_policy.zero_ai_domains_enabled
            || !self.active_policy.user_allowlist_domains.is_empty()
            || self.active_policy.red_action_policy != self.default_policy.red_action_policy
            || !self.active_policy.cross_pane_taint_tracking_enabled
            || self.active_policy.max_agent_steps > self.default_policy.max_agent_steps
    }

    /// Updates security policy **exclusively from native macOS AppKit Settings UI**
    /// (after macOS `LocalAuthentication` Touch ID / system password verification).
    ///
    /// Enforces clamping `max_agent_steps` into `1..=100` (or the contract ceiling).
    /// NEVER expose this method to `prism-mcp`, `prism-dsl`, or webpage JavaScript.
    pub fn update_policy_from_native_ui(
        &mut self,
        config: SecurityPolicyConfig,
        now: SystemTime,
    ) -> SecurityPolicyConfig {
        let ceiling = self.config.effective_max_steps_ceiling();
        let sanitized = config.sanitized(ceiling);
        self.apply_policy_update(sanitized, now)
    }

    /// Strict variant of [`Self::update_policy_from_native_ui`] that rejects out-of-range
    /// `max_agent_steps` (outside `1..=100`) with `Err(GuardError::InvalidMaxAgentSteps)`.
    pub fn try_update_policy_from_native_ui(
        &mut self,
        config: SecurityPolicyConfig,
        now: SystemTime,
    ) -> Result<SecurityPolicyConfig, GuardError> {
        let ceiling = self.config.effective_max_steps_ceiling();
        config.validate_with_ceiling(ceiling)?;
        let sanitized = config.sanitized(ceiling);
        Ok(self.apply_policy_update(sanitized, now))
    }

    fn apply_policy_update(
        &mut self,
        sanitized: SecurityPolicyConfig,
        now: SystemTime,
    ) -> SecurityPolicyConfig {
        self.active_policy = sanitized.clone();
        self.zero_ai.update_policy(&self.active_policy);
        if self.is_guard_relaxed() {
            self.relaxed_since = Some(now);
        } else {
            self.relaxed_since = None;
        }

        // Best-effort audit record for native UI policy mutation.
        let _ = self.write_audit_entry(
            now,
            AuditEventType::PolicyUpdatedFromNativeUi,
            "local:settings",
            format!(
                "policy updated via native UI (relaxed={}, red_policy={}, zero_ai={}, taint={}, max_steps={})",
                self.is_guard_relaxed(),
                self.active_policy.red_action_policy,
                self.active_policy.zero_ai_domains_enabled,
                self.active_policy.cross_pane_taint_tracking_enabled,
                self.active_policy.max_agent_steps,
            ),
            RiskTier::Yellow,
            if self.is_guard_relaxed() {
                "guard_relaxed"
            } else {
                "safe_default"
            },
            false,
        );

        sanitized
    }

    /// Checks whether the `auto_revert_minutes` window (default 30 min) has elapsed since the
    /// guard was relaxed; if so, reverts to safe defaults and returns `true`.
    pub fn check_and_apply_auto_revert(&mut self, now: SystemTime) -> bool {
        if !self.is_guard_relaxed() {
            self.relaxed_since = None;
            return false;
        }
        let Some(minutes) = self.active_policy.auto_revert_minutes else {
            // User explicitly opted into persistent session without timer.
            return false;
        };
        let Some(since) = self.relaxed_since else {
            self.relaxed_since = Some(now);
            return false;
        };

        let Ok(elapsed) = now.duration_since(since) else {
            // System clock moved backwards; do not panic or silently drop guard state.
            return false;
        };

        let limit = Duration::from_secs(u64::from(minutes).saturating_mul(60));
        if elapsed >= limit {
            self.active_policy = self.default_policy.clone();
            self.zero_ai.update_policy(&self.active_policy);
            self.relaxed_since = None;
            let _ = self.write_audit_entry(
                now,
                AuditEventType::PolicyAutoReverted,
                "local:settings",
                format!("guard auto-reverted to safe defaults after {minutes} minute(s)"),
                RiskTier::Yellow,
                "policy_auto_reverted",
                false,
            );
            return true;
        }
        false
    }

    /// Convenience wrapper around [`Self::check_and_apply_auto_revert`] using `SystemTime::now()`.
    pub fn check_and_apply_auto_revert_now(&mut self) -> bool {
        self.check_and_apply_auto_revert(SystemTime::now())
    }

    /// Handles browser window closure. Reverts to safe defaults if `auto_revert_on_window_close`
    /// is enabled and the guard is currently relaxed. Returns `true` if reverted.
    pub fn on_window_close(&mut self) -> bool {
        self.on_window_close_at(SystemTime::now())
    }

    /// Deterministic-clock version of [`Self::on_window_close`].
    pub fn on_window_close_at(&mut self, now: SystemTime) -> bool {
        if !self.is_guard_relaxed() {
            self.relaxed_since = None;
            return false;
        }
        if !self.active_policy.auto_revert_on_window_close {
            return false;
        }
        self.active_policy = self.default_policy.clone();
        self.zero_ai.update_policy(&self.active_policy);
        self.relaxed_since = None;
        let _ = self.write_audit_entry(
            now,
            AuditEventType::PolicyRevertedOnWindowClose,
            "local:settings",
            "guard auto-reverted to safe defaults on window close".to_string(),
            RiskTier::Yellow,
            "policy_reverted_on_window_close",
            false,
        );
        true
    }

    /// Immediately restores safe default policy regardless of timer or window state.
    pub fn revert_to_safe_defaults(&mut self) {
        self.active_policy = self.default_policy.clone();
        self.zero_ai.update_policy(&self.active_policy);
        self.relaxed_since = None;
    }

    /// Checks whether `url` is hard-blocked by Zero-AI under the active policy.
    pub fn is_zero_ai_blocked(&self, url: &str) -> bool {
        self.zero_ai.is_blocked(url, &self.active_policy)
    }

    /// Enforces Zero-AI policy on `url`, returning `Err(GuardError::ZeroAiDomain)` if blocked.
    pub fn check_zero_ai(&self, url: &str) -> Result<ZeroAiCheckResult, GuardError> {
        self.zero_ai.enforce_url(url, &self.active_policy)
    }

    /// Validates Zero-AI clearance and records a read from `(pane, url)` into `TaintTracker`.
    pub fn record_page_read(&mut self, pane: TargetKind, url: &str) -> Result<(), GuardError> {
        self.check_zero_ai(url)?;
        self.taint.record_read(pane, url);
        Ok(())
    }

    /// Evaluates an action using `SystemTime::now()`.
    pub fn evaluate_action(&mut self, ctx: &ActionContext) -> Result<GuardDecision, GuardError> {
        self.evaluate_action_at(ctx, SystemTime::now())
    }

    /// Evaluates an action with deterministic `now`:
    /// 1. Applies `auto_revert_minutes` expiry check before evaluating.
    /// 2. Enforces Zero-AI domain hard-block (returns `Err(GuardError::ZeroAiDomain)`).
    /// 3. Classifies deterministic Green / Yellow / Red tier.
    /// 4. Evaluates cross-origin / cross-pane Taint Tracking.
    /// 5. Resolves `requires_prompt` according to `RedActionPolicy`, mandating append-only
    ///    Audit Log persistence whenever `ExpertAutoApprove` auto-approves a Red action.
    pub fn evaluate_action_at(
        &mut self,
        ctx: &ActionContext,
        now: SystemTime,
    ) -> Result<GuardDecision, GuardError> {
        // Always check auto-revert first so an expired Expert Mode can NEVER approve an action.
        self.check_and_apply_auto_revert(now);

        let target_domain = extract_normalized_domain(&ctx.target_url);

        // 1. Zero-AI hard gate (0 bytes read / 0 actions executed).
        if let Err(err) = self
            .zero_ai
            .enforce_url(&ctx.target_url, &self.active_policy)
        {
            let _ = self.write_audit_entry(
                now,
                AuditEventType::ZeroAiBlocked,
                &target_domain,
                ctx.action_summary.clone(),
                RiskTier::Red,
                "blocked_zero_ai",
                false,
            );
            return Err(err);
        }

        // 2. Deterministic baseline tier.
        let mut tier = ctx.action_kind.baseline_tier();
        let mut is_critical_red = false;
        let mut reasons: Vec<String> = Vec::new();

        // 3a. Sensitive input types (`password`, `cc-number`, `cc-csc`, `cc-exp`).
        if let Some(raw_input_type) = ctx.input_type.as_deref() {
            let norm = raw_input_type.trim().to_ascii_lowercase();
            if self.sensitive_input_types.iter().any(|t| t == &norm) {
                tier = RiskTier::Red;
                is_critical_red = true;
                reasons.push(format!("sensitive_input_type:{norm}"));
            }
        }

        // 3b. Blocked mutating HTTP methods (`POST`, `PUT`, `DELETE`, `PATCH`).
        if let Some(raw_method) = ctx.http_method.as_deref() {
            let norm = raw_method.trim().to_ascii_uppercase();
            if self.blocked_http_methods.iter().any(|m| m == &norm) {
                tier = RiskTier::Red;
                if norm == "DELETE" {
                    is_critical_red = true;
                }
                reasons.push(format!("blocked_http_method:{norm}"));
            }
        }

        // 3c. High-risk button/element keywords (English & Traditional Chinese, case-insensitive).
        if ctx.action_kind.is_interactive() {
            let mut matched_keywords: Vec<&CompiledKeyword> = Vec::new();
            if let Some(label) = ctx.element_label.as_deref() {
                self.collect_keyword_matches(label, &mut matched_keywords);
            }
            self.collect_keyword_matches(&ctx.action_summary, &mut matched_keywords);

            for kw in matched_keywords {
                tier = RiskTier::Red;
                if kw.is_critical {
                    is_critical_red = true;
                }
                let tag = format!("high_risk_keyword:{}", kw.raw);
                if !reasons.contains(&tag) {
                    reasons.push(tag);
                }
            }
        }

        // 4. Cross-origin / cross-pane (`MainTab <-> @sidepanel`) Taint Tracking.
        let taint = self.taint.evaluate_action_taint(
            ctx.action_kind,
            &ctx.target_url,
            ctx.target_pane,
            ctx.source_origin.as_deref(),
            ctx.source_pane,
            &self.active_policy,
        );

        let is_cross_origin_taint = taint.is_cross_origin_taint;
        let is_cross_pane_taint = taint.cross_pane;
        if is_cross_origin_taint {
            tier = RiskTier::Red;
            if let Some(reason) = taint.reason {
                reasons.push(reason);
            }
        }

        // 5. Resolve confirmation requirement & mandatory Audit Log under active RedActionPolicy.
        let (allowed, requires_prompt, auto_approved_by_expert_mode) = match tier {
            RiskTier::Green | RiskTier::Yellow => (true, false, false),
            RiskTier::Red => match self.active_policy.red_action_policy {
                RedActionPolicy::Strict => (false, true, false),
                RedActionPolicy::CriticalOnly => {
                    if is_critical_red || is_cross_origin_taint {
                        (false, true, false)
                    } else {
                        (true, false, false)
                    }
                }
                RedActionPolicy::ExpertAutoApprove => (true, false, true),
            },
        };

        if auto_approved_by_expert_mode {
            // HARD INVARIANT (AGENTS.md §3.2 #3): Every Expert Mode auto-approved action
            // MUST be written to the local append-only Audit Log. Fail-closed if missing or I/O fails.
            if self.audit_log.is_none() {
                return Err(GuardError::AuditLogError(
                    "ExpertAutoApprove requires a configured local append-only AuditLog"
                        .to_string(),
                ));
            }
            self.write_audit_entry(
                now,
                AuditEventType::ExpertAutoApproved,
                &target_domain,
                ctx.action_summary.clone(),
                tier,
                "expert_auto_approved",
                is_cross_origin_taint,
            )?;
        } else if requires_prompt {
            let event_type = if is_cross_origin_taint {
                AuditEventType::TaintDetected
            } else {
                AuditEventType::RedActionPrompted
            };
            let _ = self.write_audit_entry(
                now,
                event_type,
                &target_domain,
                ctx.action_summary.clone(),
                tier,
                "prompt_required",
                is_cross_origin_taint,
            );
        } else if tier == RiskTier::Red {
            // Non-critical Red action allowed under `CriticalOnly` — audit if log configured.
            let _ = self.write_audit_entry(
                now,
                AuditEventType::ActionEvaluated,
                &target_domain,
                ctx.action_summary.clone(),
                tier,
                "allowed_non_critical_red",
                is_cross_origin_taint,
            );
        }

        let prompt = if requires_prompt {
            self.prompt_seq = self.prompt_seq.saturating_add(1);
            let (_, unix_ms) = format_utc_timestamp(now);
            Some(RedActionPrompt {
                prompt_id: format!("red-{unix_ms}-{}", self.prompt_seq),
                target_domain: target_domain.clone(),
                action_summary: ctx.action_summary.clone(),
                element_label: ctx.element_label.clone(),
                source_origin: taint.source_origin.or_else(|| ctx.source_origin.clone()),
                is_cross_origin_taint,
            })
        } else {
            None
        };

        Ok(GuardDecision {
            tier,
            allowed,
            requires_prompt,
            auto_approved_by_expert_mode,
            is_cross_origin_taint,
            is_cross_pane_taint,
            is_critical_red,
            target_domain,
            reasons,
            prompt,
        })
    }

    /// Evaluates an action and converts unapproved cross-origin/cross-pane taint directly into
    /// `Err(GuardError::TaintCrossOrigin)` (useful for MCP `ERR_TAINT_CROSS_ORIGIN` mapping).
    pub fn evaluate_action_strict_taint_at(
        &mut self,
        ctx: &ActionContext,
        now: SystemTime,
    ) -> Result<GuardDecision, GuardError> {
        let decision = self.evaluate_action_at(ctx, now)?;
        if decision.is_cross_origin_taint && decision.requires_prompt {
            return Err(GuardError::TaintCrossOrigin {
                source_origin: decision
                    .prompt
                    .as_ref()
                    .and_then(|p| p.source_origin.clone())
                    .or_else(|| ctx.source_origin.clone()),
                target_origin: crate::taint::canonical_origin(&ctx.target_url),
                cross_pane: decision.is_cross_pane_taint,
            });
        }
        Ok(decision)
    }

    fn collect_keyword_matches<'a>(&'a self, text: &str, out: &mut Vec<&'a CompiledKeyword>) {
        if text.trim().is_empty() {
            return;
        }
        let sanitized = sanitize_obfuscation(text);
        let text_lower = sanitized.to_lowercase();
        let plain_tokens = tokenize_ascii_plain(&sanitized);
        let camel_tokens = tokenize_ascii_camel(&sanitized);
        for kw in &self.high_risk_keywords {
            if kw.matches_text(&text_lower, &plain_tokens, &camel_tokens) {
                out.push(kw);
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn write_audit_entry(
        &self,
        now: SystemTime,
        event_type: AuditEventType,
        target_domain: &str,
        action_summary: String,
        tier: RiskTier,
        decision: &str,
        is_cross_origin_taint: bool,
    ) -> Result<(), GuardError> {
        let Some(log) = &self.audit_log else {
            return Ok(());
        };
        let (timestamp, timestamp_unix_ms) = format_utc_timestamp(now);
        let entry = AuditLogEntry {
            timestamp,
            timestamp_unix_ms,
            event_type,
            target_domain: target_domain.to_string(),
            action_summary,
            tier,
            decision: decision.to_string(),
            policy_mode: self.active_policy.red_action_policy,
            is_cross_origin_taint,
        };
        log.append(&entry)
    }
}

/// Strips zero-width / invisible Unicode format characters and normalizes fullwidth ASCII
/// characters (`U+FF01..=U+FF5E`, `U+3000`) to defeat red-tier keyword obfuscation bypasses.
fn sanitize_obfuscation(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for ch in text.chars() {
        match ch {
            // Zero-width spaces, joiners, soft hyphen, BOM, directional isolates/marks
            '\u{00AD}'
            | '\u{034F}'
            | '\u{061C}'
            | '\u{180E}'
            | '\u{200B}'..='\u{200F}'
            | '\u{202A}'..='\u{202E}'
            | '\u{2060}'..='\u{206F}'
            | '\u{FEFF}' => continue,
            '\u{3000}' => out.push(' '),
            '\u{FF01}'..='\u{FF5E}' => {
                let ascii = (ch as u32 - 0xFEE0) as u8 as char;
                out.push(ascii);
            }
            other => out.push(other),
        }
    }
    out
}

/// Splits ASCII words purely on non-alphanumeric boundaries and lowercases them.
/// Preserves whole words under alternating-case obfuscation (e.g. `CoMpLeTe PuRcHaSe` ->
/// `["complete", "purchase"]`).
fn tokenize_ascii_plain(text: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut current = String::new();
    for ch in text.chars() {
        if ch.is_ascii_alphanumeric() {
            current.push(ch.to_ascii_lowercase());
        } else if !current.is_empty() {
            tokens.push(std::mem::take(&mut current));
        }
    }
    if !current.is_empty() {
        tokens.push(current);
    }
    tokens
}

/// Splits ASCII segments into lowercase words, splitting on non-alphanumerics, camelCase boundaries
/// (e.g. `PayNow` -> `["pay", "now"]`), and letter/digit transitions (e.g. `Pay99` -> `["pay", "99"]`).
fn tokenize_ascii_camel(text: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut current = String::new();
    let mut prev_kind: Option<CharKind> = None;

    for ch in text.chars() {
        if !ch.is_ascii_alphanumeric() {
            if !current.is_empty() {
                tokens.push(std::mem::take(&mut current));
            }
            prev_kind = None;
            continue;
        }

        let kind = if ch.is_ascii_uppercase() {
            CharKind::Upper
        } else if ch.is_ascii_lowercase() {
            CharKind::Lower
        } else {
            CharKind::Digit
        };

        let should_split = matches!(
            (prev_kind, kind),
            (Some(CharKind::Lower), CharKind::Upper)
                | (Some(CharKind::Digit), CharKind::Upper | CharKind::Lower)
                | (Some(CharKind::Upper | CharKind::Lower), CharKind::Digit)
        );

        if should_split && !current.is_empty() {
            tokens.push(std::mem::take(&mut current));
        }

        current.push(ch.to_ascii_lowercase());
        prev_kind = Some(kind);
    }

    if !current.is_empty() {
        tokens.push(current);
    }
    tokens
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CharKind {
    Upper,
    Lower,
    Digit,
}

/// Matches an ASCII token against a single ASCII keyword while permitting standard English
/// verb/noun inflections (e.g. `payment`, `payments`, `deleted`, `submitted`, `transfers`)
/// without causing false positives such as matching `wireless` against `wire`.
fn ascii_token_matches(token: &str, keyword: &str) -> bool {
    if token == keyword {
        return true;
    }
    let Some(suffix) = token.strip_prefix(keyword) else {
        // Also handle silent-e verbs such as `delete` -> `deleting`, `authorize` -> `authorizing`,
        // `purchase` -> `purchasing`.
        if let Some(stem) = keyword.strip_suffix('e') {
            if let Some(stem_suffix) = token.strip_prefix(stem) {
                return matches!(
                    stem_suffix,
                    "ing" | "ed" | "er" | "ers" | "ation" | "ations"
                );
            }
        }
        return false;
    };

    // Standard safe inflections (deliberately excludes `less` so `wireless` never matches `wire`).
    matches!(
        suffix,
        "s" | "es"
            | "d"
            | "ed"
            | "ing"
            | "ment"
            | "ments"
            | "red"
            | "ring"
            | "ted"
            | "ting"
            | "tion"
            | "tions"
    )
}
