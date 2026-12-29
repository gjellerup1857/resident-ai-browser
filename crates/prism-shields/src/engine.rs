//! Core `ShieldsEngine` integrating Brave's `adblock-rust` engine with per-origin modes,
//! tracking parameter stripping, Cookie consent cosmetic hiding, and the YouTube 4x Live-Stream Guard.

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::RwLock;

use adblock::lists::{FilterSet, ParseOptions};
use adblock::request::Request as AdblockRequest;
use adblock::sourcemap::FilterRuleDebugInfo;
use adblock::Engine as AdblockEngine;

use crate::rules::{
    COOKIE_CONSENT_HIDE_SELECTORS, DEFAULT_AGGRESSIVE_EXTRA_RULES, DEFAULT_STANDARD_RULES,
};
use crate::tracking::strip_tracking_params;
use crate::types::{
    extract_origin_fast, normalize_origin, CosmeticResources, ShieldDecision, ShieldMode,
    ShieldsError, YouTubeLiveContext,
};
use crate::youtube::{
    is_youtube_url, should_bypass_network_request_for_live_stream, should_skip_youtube_scriptlet,
    youtube_adblock_scriptlet,
};

/// Default `adblock-rust` debug-rule retention setting for production paths.
///
/// Keeping `debug_rules = false` avoids retaining raw filter text strings for every compiled rule,
/// significantly reducing RSS memory usage while preserving full blocking and cosmetic fidelity.
/// Callers needing raw matched rule text for diagnostics can opt in via
/// [`ShieldsEngine::from_filter_list`] or [`ShieldsEngine::load_filter_list`] with `debug_rules = true`.
const DEFAULT_DEBUG_RULES: bool = false;

/// Thread-safe three-layer ad-blocking and privacy engine powered by Brave's `adblock-rust`.
///
/// - **Layer 1 (Network)**: `adblock-rust` rule matching (`Standard` + extra `Aggressive` strict layer)
///   + tracking query parameter stripping (`utm_*`, `fbclid`, `gclid`, etc.).
/// - **Layer 2 (Cosmetic)**: Domain-specific `adblock-rust` hiding selectors + Cookie consent banner
///   selectors (OneTrust, Cookiebot, Didomi, Quantcast, TrustArc, etc.).
/// - **Layer 3 (Scriptlets)**: Concise YouTube ad-blocking scriptlet protected by the dual-layer
///   (Rust + JS) **YouTube 4x Live-Stream Guard**.
pub struct ShieldsEngine {
    standard_engine: RwLock<AdblockEngine>,
    aggressive_extra_engine: RwLock<AdblockEngine>,
    modes: RwLock<HashMap<String, ShieldMode>>,
    loaded_rule_count: AtomicUsize,
}

impl Default for ShieldsEngine {
    fn default() -> Self {
        Self::new()
    }
}

impl ShieldsEngine {
    /// Creates a new `ShieldsEngine` preloaded with curated EasyList, EasyPrivacy, YouTube ad,
    /// and strict third-party Aggressive rules (`debug_rules = false` to minimize memory footprint).
    #[must_use]
    pub fn new() -> Self {
        let standard_text = join_rules(DEFAULT_STANDARD_RULES.iter().copied());
        let standard_count = DEFAULT_STANDARD_RULES.len();
        let aggressive_text = join_rules(DEFAULT_AGGRESSIVE_EXTRA_RULES.iter().copied());

        let standard_engine = build_adblock_engine(standard_text, DEFAULT_DEBUG_RULES);
        let aggressive_extra_engine = build_adblock_engine(aggressive_text, DEFAULT_DEBUG_RULES);

        Self {
            standard_engine: RwLock::new(standard_engine),
            aggressive_extra_engine: RwLock::new(aggressive_extra_engine),
            modes: RwLock::new(HashMap::new()),
            loaded_rule_count: AtomicUsize::new(standard_count),
        }
    }

    /// Creates a new `ShieldsEngine` preloaded with the built-in rules PLUS an arbitrary collection
    /// of additional ABP/uBO filter rules (`debug_rules = false` by default; use
    /// [`Self::from_filter_list`] with `debug_rules = true` for explicit rule-string debugging).
    #[must_use]
    pub fn with_filter_rules<I, S>(rules: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: AsRef<str>,
    {
        let (list_text, extra_count) = collect_rules_with_builtin(rules, true);
        let standard_engine = build_adblock_engine(list_text, DEFAULT_DEBUG_RULES);
        let aggressive_text = join_rules(DEFAULT_AGGRESSIVE_EXTRA_RULES.iter().copied());
        let aggressive_extra_engine = build_adblock_engine(aggressive_text, DEFAULT_DEBUG_RULES);

        Self {
            standard_engine: RwLock::new(standard_engine),
            aggressive_extra_engine: RwLock::new(aggressive_extra_engine),
            modes: RwLock::new(HashMap::new()),
            loaded_rule_count: AtomicUsize::new(DEFAULT_STANDARD_RULES.len() + extra_count),
        }
    }

    /// Creates a new `ShieldsEngine` directly from a raw newline-delimited ABP/uBO filter list text
    /// (zero per-line intermediate allocation, optimal for 100k–300k+ EasyList/uBO lists).
    ///
    /// When `include_builtin` is `true`, built-in curated rules are merged alongside `list_text`.
    /// When `debug_rules` is `false`, `adblock-rust` skips retaining original raw rule text to
    /// minimize memory usage and maximize throughput on massive lists.
    #[must_use]
    pub fn from_filter_list(list_text: &str, include_builtin: bool, debug_rules: bool) -> Self {
        let mut combined =
            String::with_capacity(list_text.len() + if include_builtin { 4096 } else { 0 });
        let mut count = 0usize;
        if include_builtin {
            for rule in DEFAULT_STANDARD_RULES {
                combined.push_str(rule);
                combined.push('\n');
            }
            count += DEFAULT_STANDARD_RULES.len();
        }
        combined.push_str(list_text);
        count += count_effective_rules(list_text);

        let standard_engine = build_adblock_engine(combined, debug_rules);
        let aggressive_text = join_rules(DEFAULT_AGGRESSIVE_EXTRA_RULES.iter().copied());
        let aggressive_extra_engine = build_adblock_engine(aggressive_text, debug_rules);

        Self {
            standard_engine: RwLock::new(standard_engine),
            aggressive_extra_engine: RwLock::new(aggressive_extra_engine),
            modes: RwLock::new(HashMap::new()),
            loaded_rule_count: AtomicUsize::new(count),
        }
    }

    /// Dynamically reloads the main rule set with built-in rules plus `rules`
    /// (`debug_rules = false` by default; use [`Self::load_filter_list`] with `debug_rules = true`
    /// when raw rule strings are required for debugging).
    ///
    /// Builds the new compiled `adblock-rust` flatbuffer outside the write lock so concurrent
    /// `evaluate_network_request` calls are never stalled during parsing/optimization.
    pub fn load_rules<I, S>(&self, rules: I)
    where
        I: IntoIterator<Item = S>,
        S: AsRef<str>,
    {
        let (list_text, extra_count) = collect_rules_with_builtin(rules, true);
        let new_engine = build_adblock_engine(list_text, DEFAULT_DEBUG_RULES);
        if let Ok(mut guard) = self.standard_engine.write() {
            *guard = new_engine;
            self.loaded_rule_count.store(
                DEFAULT_STANDARD_RULES.len() + extra_count,
                Ordering::Relaxed,
            );
        }
    }

    /// Dynamically reloads the main rule set from a raw newline-delimited ABP/uBO filter list text.
    pub fn load_filter_list(&self, list_text: &str, include_builtin: bool, debug_rules: bool) {
        let mut combined =
            String::with_capacity(list_text.len() + if include_builtin { 4096 } else { 0 });
        let mut count = 0usize;
        if include_builtin {
            for rule in DEFAULT_STANDARD_RULES {
                combined.push_str(rule);
                combined.push('\n');
            }
            count += DEFAULT_STANDARD_RULES.len();
        }
        combined.push_str(list_text);
        count += count_effective_rules(list_text);

        let new_engine = build_adblock_engine(combined, debug_rules);
        if let Ok(mut guard) = self.standard_engine.write() {
            *guard = new_engine;
            self.loaded_rule_count.store(count, Ordering::Relaxed);
        }
    }

    /// Returns the approximate number of loaded rules in the main engine.
    #[must_use]
    pub fn loaded_rule_count(&self) -> usize {
        self.loaded_rule_count.load(Ordering::Relaxed)
    }

    /// Sets the per-origin [`ShieldMode`] (normalizing `origin` first).
    ///
    /// Invalid or non-HTTP(S) origins are ignored safely. Use [`Self::try_set_mode`] when callers
    /// need explicit validation errors.
    pub fn set_mode(&self, origin: &str, mode: ShieldMode) {
        let _ = self.try_set_mode(origin, mode);
    }

    /// Validated variant of [`Self::set_mode`] returning the normalized origin or [`ShieldsError::InvalidOrigin`].
    pub fn try_set_mode(&self, origin: &str, mode: ShieldMode) -> Result<String, ShieldsError> {
        let normalized = normalize_origin(origin)
            .ok_or_else(|| ShieldsError::InvalidOrigin(origin.to_string()))?;

        if let Ok(mut guard) = self.modes.write() {
            if mode == ShieldMode::Standard {
                // Remove default entries so the read fast-path stays O(1) zero-alloc when empty.
                guard.remove(&normalized);
            } else {
                guard.insert(normalized.clone(), mode);
            }
        }
        Ok(normalized)
    }

    /// Queries the effective [`ShieldMode`] for `origin` (defaults to [`ShieldMode::Standard`]).
    #[must_use]
    pub fn get_mode(&self, origin: &str) -> ShieldMode {
        let Ok(guard) = self.modes.read() else {
            return ShieldMode::Standard;
        };
        if guard.is_empty() {
            return ShieldMode::Standard;
        }
        let Some(normalized) = extract_origin_fast(origin) else {
            return ShieldMode::Standard;
        };
        guard
            .get(normalized.as_ref())
            .copied()
            .unwrap_or(ShieldMode::Standard)
    }

    /// Resolves the effective `ShieldMode` for a network request, falling back from `source_url`
    /// to `request_url` if `source_url` is empty or non-HTTP(S) (e.g. `about:blank`).
    fn resolve_request_mode(&self, source_url: &str, request_url: &str) -> ShieldMode {
        let Ok(guard) = self.modes.read() else {
            return ShieldMode::Standard;
        };
        if guard.is_empty() {
            return ShieldMode::Standard;
        }
        let origin = if !source_url.is_empty() {
            extract_origin_fast(source_url).or_else(|| extract_origin_fast(request_url))
        } else {
            extract_origin_fast(request_url)
        };
        let Some(normalized) = origin else {
            return ShieldMode::Standard;
        };
        guard
            .get(normalized.as_ref())
            .copied()
            .unwrap_or(ShieldMode::Standard)
    }

    /// Synchronously evaluates a network request against per-origin mode, YouTube 4x Live-Stream Guard,
    /// `adblock-rust` filter rules, and tracking query parameter stripping.
    ///
    /// Directly backs `PrismEngine::evaluate_network_request` in `contracts/uniffi/prism_core.udl`.
    #[must_use]
    pub fn evaluate_network_request(
        &self,
        request_url: &str,
        source_url: &str,
        resource_type: &str,
    ) -> ShieldDecision {
        self.evaluate_network_request_with_live_context(
            request_url,
            source_url,
            resource_type,
            None,
        )
    }

    /// Evaluates a network request with an optional caller-supplied [`YouTubeLiveContext`].
    ///
    /// When any of the 4 YouTube live-stream guard signals is active, live stream / YouTube media
    /// requests are unconditionally allowed so live broadcasts never stall.
    #[must_use]
    pub fn evaluate_network_request_with_live_context(
        &self,
        request_url: &str,
        source_url: &str,
        resource_type: &str,
        yt_live_ctx: Option<&YouTubeLiveContext>,
    ) -> ShieldDecision {
        // 1. Check per-origin ShieldMode (fast path skips URL parsing if no overrides exist).
        let mode = self.resolve_request_mode(source_url, request_url);
        if mode == ShieldMode::Paused {
            return ShieldDecision::allow();
        }

        // 2. Rust-layer YouTube 4x Live-Stream Guard: unconditionally protect live stream requests.
        if should_bypass_network_request_for_live_stream(request_url, source_url, yt_live_ctx) {
            return ShieldDecision::allow();
        }

        // 3. Parse into `adblock-rust` Request; non-HTTP(S)/WS schemes (e.g. `data:`, `about:`) pass through.
        let adblock_req = match build_adblock_request(request_url, source_url, resource_type) {
            Some(req) => req,
            None => return ShieldDecision::allow(),
        };

        // 4. Evaluate Standard `adblock-rust` engine.
        let std_result = match self.standard_engine.read() {
            Ok(engine) => engine.check_network_request(&adblock_req),
            Err(_) => return ShieldDecision::allow(),
        };

        if std_result.should_block() {
            return ShieldDecision::blocked(format_matched_rule(std_result.filter.as_ref()));
        }

        // 5. In `Aggressive` mode, evaluate additional strict third-party tracker/fingerprint rules
        //    (respecting explicit `@@` exceptions from the standard engine).
        if mode == ShieldMode::Aggressive && std_result.exception.is_none() {
            if let Ok(agg_engine) = self.aggressive_extra_engine.read() {
                let agg_result = agg_engine.check_network_request(&adblock_req);
                if agg_result.should_block() {
                    return ShieldDecision::blocked(format_matched_rule(
                        agg_result.filter.as_ref(),
                    ));
                }
            }
        }

        // 6. Request allowed: apply `$removeparam` rewrite (if any) and strip known tracking params.
        let candidate_url = std_result.rewritten_url.as_deref().unwrap_or(request_url);
        if let Some(cleaned) = strip_tracking_params(candidate_url) {
            return ShieldDecision::redirect(
                cleaned,
                Some("prism:tracking-param-strip".to_string()),
            );
        }

        if let Some(rewritten) = std_result.rewritten_url {
            if rewritten != request_url {
                return ShieldDecision::redirect(
                    rewritten,
                    format_matched_rule(std_result.filter.as_ref()),
                );
            }
        }

        ShieldDecision::allow()
    }

    /// Computes cosmetic hiding CSS selectors and scriptlets to inject on page load (`OnLoadEnd`).
    ///
    /// - Respects per-origin `ShieldMode::Paused` (returns empty resources).
    /// - Merges `adblock-rust` URL-specific cosmetic selectors with Cookie Consent hiding selectors
    ///   (OneTrust, Cookiebot, Didomi, Quantcast, TrustArc, etc.).
    /// - For YouTube domains (`youtube.com`, `m.youtube.com`, `music.youtube.com`, etc.), emits the
    ///   YouTube ad-blocking scriptlet UNLESS any of the 4 YouTube live-stream guard signals is
    ///   triggered (Rust layer); the emitted JS scriptlet also re-enforces all 4 live guards at runtime.
    #[must_use]
    pub fn cosmetic_and_scriptlets_for_url(
        &self,
        page_url: &str,
        yt_live_ctx: Option<&YouTubeLiveContext>,
    ) -> CosmeticResources {
        if self.get_mode(page_url) == ShieldMode::Paused {
            return CosmeticResources::default();
        }

        let mut selector_set: HashSet<String> = HashSet::new();
        let mut injected_script = String::new();

        if let Ok(engine) = self.standard_engine.read() {
            let url_resources = engine.url_cosmetic_resources(page_url);
            for sel in url_resources.hide_selectors {
                selector_set.insert(sel);
            }
            if !url_resources.injected_script.is_empty() {
                injected_script.push_str(&url_resources.injected_script);
            }
        }

        // Merge Cookie consent banner hiding selectors (OneTrust, Cookiebot, Didomi, etc.).
        for &cookie_sel in COOKIE_CONSENT_HIDE_SELECTORS {
            selector_set.insert(cookie_sel.to_string());
        }

        let mut live_guard_triggered = false;
        if is_youtube_url(page_url) {
            if should_skip_youtube_scriptlet(page_url, yt_live_ctx) {
                // Rust-layer 4x Live-Stream Guard triggered: suppress destructive scriptlets so live
                // streams never stall or buffer indefinitely.
                live_guard_triggered = true;
                injected_script.clear();
            } else {
                if !injected_script.is_empty() {
                    injected_script.push('\n');
                }
                injected_script.push_str(youtube_adblock_scriptlet());
            }
        }

        let mut hide_selectors: Vec<String> = selector_set.into_iter().collect();
        hide_selectors.sort_unstable();

        CosmeticResources {
            hide_selectors,
            injected_script,
            live_guard_triggered,
        }
    }

    /// Queries generic class/id cosmetic hiding selectors discovered dynamically on the page DOM
    /// (forwarding to `adblock-rust`'s `hidden_class_id_selectors` while respecting `Paused` mode).
    #[must_use]
    pub fn hidden_class_id_selectors(
        &self,
        page_url: &str,
        classes: &[&str],
        ids: &[&str],
    ) -> Vec<String> {
        if self.get_mode(page_url) == ShieldMode::Paused {
            return Vec::new();
        }
        let Ok(engine) = self.standard_engine.read() else {
            return Vec::new();
        };
        let url_resources = engine.url_cosmetic_resources(page_url);
        if url_resources.generichide {
            return Vec::new();
        }
        engine.hidden_class_id_selectors(classes, ids, &url_resources.exceptions)
    }
}

fn build_adblock_engine(list_text: String, debug: bool) -> AdblockEngine {
    let mut filter_set = FilterSet::new(debug);
    filter_set.add_filter_list(list_text, ParseOptions::default());
    AdblockEngine::new_with_filter_set(filter_set)
}

fn build_adblock_request(
    request_url: &str,
    source_url: &str,
    resource_type: &str,
) -> Option<AdblockRequest> {
    let req_type = if resource_type.is_empty() {
        "other"
    } else {
        resource_type
    };
    match AdblockRequest::new(request_url, source_url, req_type, "") {
        Ok(req) => Some(req),
        Err(_) if !source_url.is_empty() => AdblockRequest::new(request_url, "", req_type, "").ok(),
        Err(_) => None,
    }
}

fn format_matched_rule(info: Option<&FilterRuleDebugInfo>) -> Option<String> {
    let debug = info?;
    if let Some(raw) = &debug.raw_line {
        Some(raw.clone())
    } else if let Some(loc) = &debug.source_location {
        Some(format!("rule@{loc}"))
    } else {
        Some("adblock:matched".to_string())
    }
}

fn join_rules<'a>(rules: impl IntoIterator<Item = &'a str>) -> String {
    let mut out = String::with_capacity(4096);
    for rule in rules {
        out.push_str(rule);
        out.push('\n');
    }
    out
}

fn collect_rules_with_builtin<I, S>(rules: I, include_builtin: bool) -> (String, usize)
where
    I: IntoIterator<Item = S>,
    S: AsRef<str>,
{
    let mut out = String::with_capacity(8192);
    if include_builtin {
        for &rule in DEFAULT_STANDARD_RULES {
            out.push_str(rule);
            out.push('\n');
        }
    }
    let mut extra_count = 0usize;
    for rule in rules {
        let s = rule.as_ref().trim();
        if s.is_empty() || s.starts_with('!') {
            continue;
        }
        out.push_str(s);
        out.push('\n');
        extra_count += 1;
    }
    (out, extra_count)
}

fn count_effective_rules(list_text: &str) -> usize {
    list_text
        .lines()
        .filter(|line| {
            let t = line.trim();
            !t.is_empty() && !t.starts_with('!') && !t.starts_with('[')
        })
        .count()
}
