use std::borrow::Cow;
#[cfg(test)]
use std::sync::atomic::{AtomicUsize, Ordering};

use url::Url;

use crate::types::{GuardError, SecurityPolicyConfig};

#[cfg(test)]
static PATTERN_COMPILE_CALLS: AtomicUsize = AtomicUsize::new(0);

/// Pre-compiled domain + optional path-prefix rule for Zero-AI blocklist and allowlist matching.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CompiledDomainRule {
    raw: String,
    host_base: String,
    include_subdomains: bool,
    path_rule: Option<PathRule>,
}

impl CompiledDomainRule {
    /// Returns the trimmed original pattern string.
    pub fn raw(&self) -> &str {
        &self.raw
    }

    /// Returns the normalized lowercase base domain without leading `*.` or trailing `.`.
    pub fn host_base(&self) -> &str {
        &self.host_base
    }

    /// Returns `true` if subdomains of [`Self::host_base`] also match this rule.
    pub const fn include_subdomains(&self) -> bool {
        self.include_subdomains
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum PathRule {
    /// Prefix match from `path*` (e.g., `/dashboard*` matches `/dashboard`, `/dashboard/`, `/dashboard/payments`).
    Prefix(String),
    /// Exact path or sub-path boundary match (e.g., `/dashboard` matches `/dashboard` or `/dashboard/...`).
    Segment(String),
}

/// Detailed result of evaluating a URL against the Zero-AI policy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ZeroAiCheckResult {
    /// Hard-blocked: zero bytes may be read or sent to any LLM or MCP client.
    Blocked { matched_pattern: String },
    /// URL matched a Zero-AI rule, but Zero-AI enforcement is globally disabled in Expert Mode.
    BypassedPolicyDisabled { matched_pattern: String },
    /// URL matched a Zero-AI rule, but is explicitly exempted by `user_allowlist_domains`.
    BypassedUserAllowlist {
        matched_pattern: String,
        allowlist_rule: String,
    },
    /// URL does not match any Zero-AI domain pattern.
    Allowed,
}

impl ZeroAiCheckResult {
    pub const fn is_blocked(&self) -> bool {
        matches!(self, Self::Blocked { .. })
    }
}

/// Deterministic matcher for Zero-AI sensitive domains and path prefixes.
///
/// Both blocklist patterns and user allowlist rules are pre-compiled into structured
/// [`CompiledDomainRule`] arrays at construction and whenever [`Self::update_policy`] or
/// [`Self::reload`] is called, keeping hot-path URL evaluation free of repeated rule parsing.
#[derive(Debug, Clone)]
pub struct ZeroAiMatcher {
    patterns: Vec<CompiledDomainRule>,
    compiled_allowlist: Vec<CompiledDomainRule>,
    compiled_allowlist_raw: Vec<String>,
    zero_ai_domains_enabled: bool,
}

impl ZeroAiMatcher {
    /// Compiles a list of Zero-AI domain patterns (such as `[zero_ai_domains].patterns`).
    pub fn new<S: AsRef<str>>(raw_patterns: &[S]) -> Result<Self, GuardError> {
        let patterns = compile_blocklist_rules(raw_patterns)?;
        Ok(Self {
            patterns,
            compiled_allowlist: Vec::new(),
            compiled_allowlist_raw: Vec::new(),
            zero_ai_domains_enabled: true,
        })
    }

    /// Compiles both Zero-AI blocklist patterns and `policy.user_allowlist_domains` upfront.
    pub fn with_policy<S: AsRef<str>>(
        raw_patterns: &[S],
        policy: &SecurityPolicyConfig,
    ) -> Result<Self, GuardError> {
        let mut matcher = Self::new(raw_patterns)?;
        matcher.update_policy(policy);
        Ok(matcher)
    }

    /// Pre-compiles `policy.user_allowlist_domains` and updates the cached policy toggle so
    /// subsequent `evaluate_url()` / `evaluate_url_active()` calls perform zero rule recompilation.
    pub fn update_policy(&mut self, policy: &SecurityPolicyConfig) {
        self.zero_ai_domains_enabled = policy.zero_ai_domains_enabled;
        if self.compiled_allowlist_raw != policy.user_allowlist_domains {
            self.compiled_allowlist = compile_allowlist_rules(&policy.user_allowlist_domains);
            self.compiled_allowlist_raw = policy.user_allowlist_domains.clone();
        }
    }

    /// Atomically reloads and pre-compiles both blocklist patterns and user allowlist rules.
    ///
    /// If any blocklist pattern is invalid, the existing compiled rules remain untouched.
    pub fn reload<S: AsRef<str>, A: AsRef<str>>(
        &mut self,
        raw_patterns: &[S],
        raw_allowlist: &[A],
    ) -> Result<(), GuardError> {
        let patterns = compile_blocklist_rules(raw_patterns)?;
        self.patterns = patterns;
        self.reload_allowlist(raw_allowlist);
        Ok(())
    }

    /// Pre-compiles a new list of user allowlist rules (ignoring invalid/overly broad wildcards).
    pub fn reload_allowlist<S: AsRef<str>>(&mut self, raw_allowlist: &[S]) {
        self.compiled_allowlist = compile_allowlist_rules(raw_allowlist);
        self.compiled_allowlist_raw = raw_allowlist
            .iter()
            .map(|r| r.as_ref().to_string())
            .collect();
    }

    /// Returns the number of compiled Zero-AI blocklist patterns.
    pub fn len(&self) -> usize {
        self.patterns.len()
    }

    /// Returns true if no blocklist patterns are loaded.
    pub fn is_empty(&self) -> bool {
        self.patterns.is_empty()
    }

    /// Returns the pre-compiled Zero-AI blocklist rules (read-only).
    pub fn compiled_blocklist(&self) -> &[CompiledDomainRule] {
        &self.patterns
    }

    /// Returns the pre-compiled user allowlist rules (read-only).
    pub fn compiled_allowlist(&self) -> &[CompiledDomainRule] {
        &self.compiled_allowlist
    }

    /// Checks whether `raw_url` matches any built-in Zero-AI pattern, ignoring policy overrides.
    /// Returns the first matched pattern string if matched.
    pub fn match_raw_url(&self, raw_url: &str) -> Option<&str> {
        let ParsedTargetUrl::Network(parsed) = parse_target_url(raw_url) else {
            return None;
        };
        let target = parsed.as_normalized_ref()?;
        for pat in &self.patterns {
            if target.matches_pattern(pat) {
                return Some(pat.raw.as_str());
            }
        }
        None
    }

    /// Evaluates `raw_url` against the matcher's pre-compiled blocklist and the policy cached by
    /// the latest [`Self::update_policy`] / [`Self::with_policy`] / [`Self::reload_allowlist`] call.
    pub fn evaluate_url_active(&self, raw_url: &str) -> ZeroAiCheckResult {
        self.evaluate_url_with_precompiled(
            raw_url,
            self.zero_ai_domains_enabled,
            &self.compiled_allowlist,
        )
    }

    /// Evaluates `raw_url` under the active `SecurityPolicyConfig`
    /// (`zero_ai_domains_enabled` and `user_allowlist_domains`).
    ///
    /// Fast path: when `policy.user_allowlist_domains` is empty or matches the rules pre-compiled
    /// via [`Self::update_policy`] / [`Self::with_policy`], matching runs purely against
    /// `self.compiled_allowlist` with zero rule recompilation and zero allowlist string allocation.
    ///
    /// Security invariant (Fail-Closed / CWE-636):
    /// - Explicitly safe empty internal pages (`about:blank`) are allowed.
    /// - Wrapper schemes (`blob:`, `filesystem:`, `view-source:`) are unwrapped up to a bounded
    ///   depth so their inner origin URL is evaluated against Zero-AI domain/path rules.
    /// - Any empty, malformed, excessively nested, opaque (`blob:null/...`), or untrusted-scheme
    ///   URL (`data:`, `javascript:`, `file:`, `chrome:`, `prism://`, `about:srcdoc`, etc.)
    ///   ALWAYS fails closed as `ZeroAiCheckResult::Blocked`.
    pub fn evaluate_url(&self, raw_url: &str, policy: &SecurityPolicyConfig) -> ZeroAiCheckResult {
        if policy.user_allowlist_domains.is_empty() {
            return self.evaluate_url_with_precompiled(
                raw_url,
                policy.zero_ai_domains_enabled,
                &[],
            );
        }
        if self.compiled_allowlist_raw == policy.user_allowlist_domains {
            return self.evaluate_url_with_precompiled(
                raw_url,
                policy.zero_ai_domains_enabled,
                &self.compiled_allowlist,
            );
        }

        // Backward-compatibility fallback for standalone callers passing an ad-hoc policy
        // without calling `update_policy()` first.
        let parsed = match parse_target_url(raw_url) {
            ParsedTargetUrl::SafeInternalPage => return ZeroAiCheckResult::Allowed,
            ParsedTargetUrl::InvalidOrUntrusted(reason) => {
                return ZeroAiCheckResult::Blocked {
                    matched_pattern: format!("fail-closed:{reason}"),
                };
            }
            ParsedTargetUrl::Network(target) => target,
        };
        let Some(target) = parsed.as_normalized_ref() else {
            return ZeroAiCheckResult::Blocked {
                matched_pattern: "fail-closed:invalid-host".to_string(),
            };
        };

        let Some(matched_pat) = self.patterns.iter().find(|pat| target.matches_pattern(pat)) else {
            return ZeroAiCheckResult::Allowed;
        };

        if !policy.zero_ai_domains_enabled {
            return ZeroAiCheckResult::BypassedPolicyDisabled {
                matched_pattern: matched_pat.raw.clone(),
            };
        }

        for allow_raw in &policy.user_allowlist_domains {
            if let Ok(allow_pat) = compile_pattern(allow_raw, true) {
                if target.matches_pattern(&allow_pat) {
                    return ZeroAiCheckResult::BypassedUserAllowlist {
                        matched_pattern: matched_pat.raw.clone(),
                        allowlist_rule: allow_pat.raw,
                    };
                }
            }
        }

        ZeroAiCheckResult::Blocked {
            matched_pattern: matched_pat.raw.clone(),
        }
    }

    fn evaluate_url_with_precompiled(
        &self,
        raw_url: &str,
        zero_ai_domains_enabled: bool,
        allowlist: &[CompiledDomainRule],
    ) -> ZeroAiCheckResult {
        let parsed = match parse_target_url(raw_url) {
            ParsedTargetUrl::SafeInternalPage => return ZeroAiCheckResult::Allowed,
            ParsedTargetUrl::InvalidOrUntrusted(reason) => {
                return ZeroAiCheckResult::Blocked {
                    matched_pattern: format!("fail-closed:{reason}"),
                };
            }
            ParsedTargetUrl::Network(target) => target,
        };
        let Some(target) = parsed.as_normalized_ref() else {
            return ZeroAiCheckResult::Blocked {
                matched_pattern: "fail-closed:invalid-host".to_string(),
            };
        };

        let Some(matched_pat) = self.patterns.iter().find(|pat| target.matches_pattern(pat)) else {
            return ZeroAiCheckResult::Allowed;
        };

        if !zero_ai_domains_enabled {
            return ZeroAiCheckResult::BypassedPolicyDisabled {
                matched_pattern: matched_pat.raw.clone(),
            };
        }

        for allow_pat in allowlist {
            if target.matches_pattern(allow_pat) {
                return ZeroAiCheckResult::BypassedUserAllowlist {
                    matched_pattern: matched_pat.raw.clone(),
                    allowlist_rule: allow_pat.raw.clone(),
                };
            }
        }

        ZeroAiCheckResult::Blocked {
            matched_pattern: matched_pat.raw.clone(),
        }
    }

    /// Convenience helper returning `true` iff the URL must be hard-blocked under `policy`
    /// without allocating result strings on the hot path.
    pub fn is_blocked(&self, raw_url: &str, policy: &SecurityPolicyConfig) -> bool {
        let parsed = match parse_target_url(raw_url) {
            ParsedTargetUrl::SafeInternalPage => return false,
            ParsedTargetUrl::InvalidOrUntrusted(_) => return true,
            ParsedTargetUrl::Network(target) => target,
        };
        let Some(target) = parsed.as_normalized_ref() else {
            return true;
        };

        if !self.patterns.iter().any(|pat| target.matches_pattern(pat)) {
            return false;
        }
        if !policy.zero_ai_domains_enabled {
            return false;
        }
        if policy.user_allowlist_domains.is_empty() {
            return true;
        }
        if self.compiled_allowlist_raw == policy.user_allowlist_domains {
            return !self
                .compiled_allowlist
                .iter()
                .any(|allow_pat| target.matches_pattern(allow_pat));
        }

        !policy.user_allowlist_domains.iter().any(|allow_raw| {
            compile_pattern(allow_raw, true)
                .is_ok_and(|allow_pat| target.matches_pattern(&allow_pat))
        })
    }

    /// Convenience helper returning `true` iff the URL must be hard-blocked under the cached
    /// active policy (set via [`Self::update_policy`]).
    pub fn is_blocked_active(&self, raw_url: &str) -> bool {
        let parsed = match parse_target_url(raw_url) {
            ParsedTargetUrl::SafeInternalPage => return false,
            ParsedTargetUrl::InvalidOrUntrusted(_) => return true,
            ParsedTargetUrl::Network(target) => target,
        };
        let Some(target) = parsed.as_normalized_ref() else {
            return true;
        };

        if !self.patterns.iter().any(|pat| target.matches_pattern(pat)) {
            return false;
        }
        if !self.zero_ai_domains_enabled {
            return false;
        }
        !self
            .compiled_allowlist
            .iter()
            .any(|allow_pat| target.matches_pattern(allow_pat))
    }

    /// Enforces Zero-AI blocking and returns `Err(GuardError::ZeroAiDomain)` if blocked.
    pub fn enforce_url(
        &self,
        raw_url: &str,
        policy: &SecurityPolicyConfig,
    ) -> Result<ZeroAiCheckResult, GuardError> {
        let res = self.evaluate_url(raw_url, policy);
        if let ZeroAiCheckResult::Blocked { matched_pattern } = res {
            return Err(GuardError::ZeroAiDomain {
                url: raw_url.to_string(),
                matched_pattern,
            });
        }
        Ok(res)
    }
}

fn compile_blocklist_rules<S: AsRef<str>>(
    raw_patterns: &[S],
) -> Result<Vec<CompiledDomainRule>, GuardError> {
    let mut patterns = Vec::with_capacity(raw_patterns.len());
    for raw in raw_patterns {
        let compiled = compile_pattern(raw.as_ref(), false)?;
        patterns.push(compiled);
    }
    Ok(patterns)
}

fn compile_allowlist_rules<S: AsRef<str>>(raw_allowlist: &[S]) -> Vec<CompiledDomainRule> {
    let mut compiled = Vec::with_capacity(raw_allowlist.len());
    for raw in raw_allowlist {
        // Reject overly broad wildcards (e.g. "*", "*.*", "*.com") inside allowlists so users
        // cannot accidentally disable the entire Zero-AI shield via allowlist typos.
        if let Ok(rule) = compile_pattern(raw.as_ref(), true) {
            compiled.push(rule);
        }
    }
    compiled
}

/// Maximum nesting depth when unwrapping origin-wrapping schemes
/// (`blob:`, `filesystem:`, `view-source:`) before failing closed.
const MAX_WRAPPER_SCHEME_DEPTH: usize = 8;

/// Wrapper schemes whose inner payload encodes a real origin URL.
const WRAPPER_SCHEME_PREFIXES: &[&str] = &["blob:", "filesystem:", "view-source:"];

struct ParsedNetworkUrl {
    url: Url,
    saw_filesystem_wrapper: bool,
}

impl ParsedNetworkUrl {
    fn as_normalized_ref(&self) -> Option<NormalizedTargetRef<'_>> {
        let host_raw = self.url.host_str()?.trim_end_matches('.');
        if host_raw.is_empty() || host_raw.starts_with('.') || host_raw.contains("..") {
            return None;
        }
        let host = if host_raw.bytes().any(|b| b.is_ascii_uppercase()) {
            Cow::Owned(host_raw.to_ascii_lowercase())
        } else {
            Cow::Borrowed(host_raw)
        };
        let normalized_path = normalize_path_cow(self.url.path());
        Some(NormalizedTargetRef {
            host,
            normalized_path,
            saw_filesystem_wrapper: self.saw_filesystem_wrapper,
        })
    }
}

struct NormalizedTargetRef<'a> {
    host: Cow<'a, str>,
    normalized_path: Cow<'a, str>,
    saw_filesystem_wrapper: bool,
}

impl NormalizedTargetRef<'_> {
    fn alt_filesystem_path(&self) -> Option<&str> {
        if self.saw_filesystem_wrapper {
            strip_filesystem_storage_prefix(self.normalized_path.as_ref())
        } else {
            None
        }
    }

    fn matches_pattern(&self, pat: &CompiledDomainRule) -> bool {
        pat.matches(self.host.as_ref(), self.normalized_path.as_ref())
            || self
                .alt_filesystem_path()
                .is_some_and(|alt| pat.matches(self.host.as_ref(), alt))
    }
}

enum ParsedTargetUrl {
    /// Explicitly permitted benign internal page with no sensitive user/origin data (`about:blank`).
    SafeInternalPage,
    /// Valid `http://` or `https://` target (directly or after unwrapping wrapper schemes).
    Network(ParsedNetworkUrl),
    /// Empty, malformed, control-character-bearing, excessively nested, opaque (`blob:null/...`),
    /// or untrusted-scheme URL. Must always fail closed.
    InvalidOrUntrusted(&'static str),
}

impl CompiledDomainRule {
    fn matches(&self, host: &str, normalized_path: &str) -> bool {
        let host_matched = if self.include_subdomains {
            host == self.host_base
                || (host.len() > self.host_base.len()
                    && host.ends_with(&self.host_base)
                    && host.as_bytes()[host.len() - self.host_base.len() - 1] == b'.')
        } else {
            host == self.host_base
        };

        if !host_matched {
            return false;
        }

        match &self.path_rule {
            None => true,
            Some(PathRule::Prefix(prefix)) => normalized_path.starts_with(prefix),
            Some(PathRule::Segment(segment)) => {
                normalized_path == segment
                    || normalized_path
                        .strip_prefix(segment)
                        .is_some_and(|rest| rest.starts_with('/'))
            }
        }
    }
}

fn compile_pattern(
    raw: &str,
    reject_broad_wildcard: bool,
) -> Result<CompiledDomainRule, GuardError> {
    #[cfg(test)]
    PATTERN_COMPILE_CALLS.fetch_add(1, Ordering::Relaxed);

    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(GuardError::InvalidPattern {
            pattern: raw.to_string(),
            reason: "pattern cannot be empty".to_string(),
        });
    }

    // Strip optional scheme if user pasted a full URL into allowlist (e.g. "https://chase.com").
    let without_scheme = trimmed
        .strip_prefix("https://")
        .or_else(|| trimmed.strip_prefix("http://"))
        .unwrap_or(trimmed);

    // Strip query or fragment if accidentally included.
    let without_query = without_scheme
        .split(['?', '#'])
        .next()
        .unwrap_or(without_scheme);

    let (host_part, path_part) = match without_query.find('/') {
        Some(idx) => (&without_query[..idx], Some(&without_query[idx..])),
        None => (without_query, None),
    };

    // Strip optional port from host pattern (e.g. `chase.com:443`).
    let host_no_port = host_part.split(':').next().unwrap_or(host_part);

    let (include_subdomains, base_raw) = if let Some(stripped) = host_no_port.strip_prefix("*.") {
        (true, stripped)
    } else if host_no_port == "*" {
        return Err(GuardError::InvalidPattern {
            pattern: raw.to_string(),
            reason: "bare wildcard '*' host is forbidden".to_string(),
        });
    } else {
        (false, host_no_port)
    };

    let host_base = base_raw.trim_end_matches('.').to_ascii_lowercase();
    if host_base.is_empty() || host_base.contains('*') {
        return Err(GuardError::InvalidPattern {
            pattern: raw.to_string(),
            reason: "host base must be a concrete domain without interior wildcards".to_string(),
        });
    }

    if reject_broad_wildcard && !host_base.contains('.') && host_base != "localhost" {
        return Err(GuardError::InvalidPattern {
            pattern: raw.to_string(),
            reason: "allowlist domain must contain at least one dot (TLD-only wildcard rejected)"
                .to_string(),
        });
    }

    let path_rule = path_part.and_then(|p| {
        if p == "/" || p == "/*" {
            None
        } else if let Some(prefix_raw) = p.strip_suffix('*') {
            let keep_trailing_slash = prefix_raw.ends_with('/') && prefix_raw.len() > 1;
            let mut normalized = normalize_path_cow(prefix_raw).into_owned();
            if normalized.is_empty() || normalized == "/" {
                None
            } else {
                if keep_trailing_slash && !normalized.ends_with('/') {
                    normalized.push('/');
                }
                Some(PathRule::Prefix(normalized))
            }
        } else {
            let normalized = normalize_path_cow(p);
            let trimmed_slash = normalized.trim_end_matches('/').to_string();
            if trimmed_slash.is_empty() {
                None
            } else {
                Some(PathRule::Segment(trimmed_slash))
            }
        }
    });

    Ok(CompiledDomainRule {
        raw: trimmed.to_string(),
        host_base,
        include_subdomains,
        path_rule,
    })
}

/// Parses a URL (or bare `host/path` without scheme) into a fail-closed classification.
///
/// - Rejects ASCII control characters (`< 0x20` or `0x7F`) before parsing so WHATWG URL
///   normalization cannot silently strip tabs/newlines to evade checks.
/// - Permits only bare `about:blank` as a benign internal page.
/// - Iteratively unwraps nested `blob:`, `filesystem:`, and `view-source:` wrappers up to
///   `MAX_WRAPPER_SCHEME_DEPTH` and requires the unwrapped inner URL to be an explicit
///   `http://` or `https://` URL (blocking opaque origins such as `blob:null/...`).
/// - Rejects all untrusted schemes (`data:`, `javascript:`, `file:`, `chrome:`, `prism://`,
///   `about:srcdoc`, `ftp:`, etc.) and malformed authorities (including backslashes) fail-closed.
fn parse_target_url(raw_url: &str) -> ParsedTargetUrl {
    if raw_url.bytes().any(|b| b < 0x20 || b == 0x7F) {
        return ParsedTargetUrl::InvalidOrUntrusted("control-character");
    }

    let trimmed = raw_url.trim();
    if trimmed.is_empty() {
        return ParsedTargetUrl::InvalidOrUntrusted("empty-url");
    }

    // Only bare `about:blank` and the empty new-tab start page `prism://newtab` (without
    // query/fragment/subpath) are explicitly safe internal pages with no sensitive data.
    // All other `prism://` pages (`prism://settings/*`, `prism://history`, `prism://passwords`,
    // etc.) remain fail-closed `InvalidOrUntrusted`.
    if trimmed.eq_ignore_ascii_case("about:blank")
        || trimmed.eq_ignore_ascii_case("prism://newtab")
        || trimmed.eq_ignore_ascii_case("prism://newtab/")
    {
        return ParsedTargetUrl::SafeInternalPage;
    }

    // Iteratively unwrap nested origin-wrapping schemes (`blob:`, `filesystem:`, `view-source:`).
    let mut candidate = trimmed;
    let mut unwrap_depth = 0usize;
    let mut saw_filesystem_wrapper = false;

    loop {
        let matched_wrapper = WRAPPER_SCHEME_PREFIXES
            .iter()
            .copied()
            .find(|prefix| strip_ascii_prefix(candidate, prefix).is_some());

        let Some(wrapper) = matched_wrapper else {
            break;
        };

        if unwrap_depth >= MAX_WRAPPER_SCHEME_DEPTH {
            return ParsedTargetUrl::InvalidOrUntrusted("wrapper-depth-exceeded");
        }
        unwrap_depth += 1;
        if wrapper == "filesystem:" {
            saw_filesystem_wrapper = true;
        }

        candidate = strip_ascii_prefix(candidate, wrapper).unwrap_or("");
        if candidate.is_empty() {
            return ParsedTargetUrl::InvalidOrUntrusted("empty-wrapped-url");
        }
    }

    let parsed = if let Some(scheme_sep) = candidate.find("://") {
        let raw_scheme = &candidate[..scheme_sep];
        if !raw_scheme.eq_ignore_ascii_case("http") && !raw_scheme.eq_ignore_ascii_case("https") {
            return ParsedTargetUrl::InvalidOrUntrusted("untrusted-scheme");
        }

        let after_scheme = &candidate[scheme_sep + 3..];
        let authority_end = after_scheme
            .find(['/', '?', '#'])
            .unwrap_or(after_scheme.len());
        let authority = &after_scheme[..authority_end];
        if authority.is_empty()
            || authority.contains('\\')
            || authority.contains(char::is_whitespace)
        {
            return ParsedTargetUrl::InvalidOrUntrusted("invalid-authority");
        }

        match Url::parse(candidate) {
            Ok(u) => u,
            Err(_) => return ParsedTargetUrl::InvalidOrUntrusted("invalid-url"),
        }
    } else {
        // Unwrapped payloads from `blob:`, `filesystem:`, or `view-source:` MUST contain an
        // explicit `http://` or `https://` origin. Opaque payloads like `blob:null/uuid`,
        // `blob:about:blank`, or `view-source:data:...` must always fail closed.
        if unwrap_depth > 0 {
            return ParsedTargetUrl::InvalidOrUntrusted("invalid-wrapped-origin");
        }

        if candidate.contains(char::is_whitespace) {
            return ParsedTargetUrl::InvalidOrUntrusted("invalid-url");
        }

        let authority_end = candidate.find(['/', '?', '#']).unwrap_or(candidate.len());
        let authority = &candidate[..authority_end];
        if authority.is_empty() || authority.contains('\\') {
            return ParsedTargetUrl::InvalidOrUntrusted("invalid-authority");
        }

        if !is_valid_bare_domain_authority(authority) {
            if authority.contains(':') {
                return ParsedTargetUrl::InvalidOrUntrusted("untrusted-scheme");
            }
            return ParsedTargetUrl::InvalidOrUntrusted("invalid-url");
        }

        // Fallback for bare domain inputs like `chase.com/login` so callers omitting scheme
        // cannot bypass Zero-AI matching.
        match Url::parse(&format!("https://{candidate}")) {
            Ok(u) => u,
            Err(_) => return ParsedTargetUrl::InvalidOrUntrusted("invalid-url"),
        }
    };

    if !matches!(parsed.scheme(), "http" | "https") {
        return ParsedTargetUrl::InvalidOrUntrusted("untrusted-scheme");
    }

    let Some(host_raw) = parsed.host_str() else {
        return ParsedTargetUrl::InvalidOrUntrusted("missing-host");
    };
    let host_trimmed = host_raw.trim_end_matches('.');
    if host_trimmed.is_empty() || host_trimmed.starts_with('.') || host_trimmed.contains("..") {
        return ParsedTargetUrl::InvalidOrUntrusted("invalid-host");
    }

    ParsedTargetUrl::Network(ParsedNetworkUrl {
        url: parsed,
        saw_filesystem_wrapper,
    })
}

fn strip_ascii_prefix<'a>(input: &'a str, ascii_prefix: &str) -> Option<&'a str> {
    let prefix_len = ascii_prefix.len();
    let head = input.get(..prefix_len)?;
    if head.eq_ignore_ascii_case(ascii_prefix) {
        Some(&input[prefix_len..])
    } else {
        None
    }
}

/// Returns `true` only when a scheme-less authority looks like a concrete `host[:port]`
/// (e.g. `chase.com` or `chase.com:443`), rejecting untrusted schemes (`javascript:...`,
/// `data:...`, `about:srcdoc`) and opaque single labels (`null`, `invalid`).
fn is_valid_bare_domain_authority(authority: &str) -> bool {
    let host_part = match authority.split_once(':') {
        Some((host, port)) => {
            if port.is_empty() || !port.bytes().all(|b| b.is_ascii_digit()) {
                return false;
            }
            host
        }
        None => authority,
    };

    let trimmed_host = host_part.trim_end_matches('.');
    if trimmed_host.is_empty() || trimmed_host.starts_with('.') || trimmed_host.contains("..") {
        return false;
    }

    trimmed_host.contains('.') || trimmed_host.eq_ignore_ascii_case("localhost")
}

/// Strips Chromium/W3C `filesystem:` storage-type prefix (`/temporary` or `/persistent`)
/// from an already normalized lowercase path so path-scoped Zero-AI rules still match.
fn strip_filesystem_storage_prefix(normalized_path: &str) -> Option<&str> {
    for prefix in ["/temporary", "/persistent"] {
        if let Some(rest) = normalized_path.strip_prefix(prefix) {
            if rest.is_empty() {
                return Some("/");
            }
            if rest.starts_with('/') {
                return Some(rest);
            }
        }
    }
    None
}

/// Extracts a normalized lowercase hostname from a URL string for display and audit logging.
pub(crate) fn extract_normalized_domain(raw_url: &str) -> String {
    match parse_target_url(raw_url) {
        ParsedTargetUrl::Network(t) => t
            .as_normalized_ref()
            .map(|norm| norm.host.into_owned())
            .unwrap_or_else(|| raw_url.trim().to_string()),
        ParsedTargetUrl::SafeInternalPage | ParsedTargetUrl::InvalidOrUntrusted(_) => {
            raw_url.trim().to_string()
        }
    }
}

/// Returns `true` if `path` is already canonical lowercase, has no `%` escapes, no `//`,
/// no `.` / `..` segments, and no redundant trailing slash (except root `"/"`).
#[inline]
fn is_already_normalized_path(path: &str) -> bool {
    if path == "/" {
        return true;
    }
    let bytes = path.as_bytes();
    if bytes.is_empty() || bytes[0] != b'/' || bytes[bytes.len() - 1] == b'/' {
        return false;
    }
    if bytes.iter().any(|&b| b == b'%' || b.is_ascii_uppercase()) {
        return false;
    }
    for seg in path[1..].split('/') {
        if seg.is_empty() || seg == "." || seg == ".." {
            return false;
        }
    }
    true
}

/// Percent-decodes safe ASCII characters, collapses consecutive slashes, resolves `.` / `..`,
/// and lowercases ASCII characters to defeat path-casing and encoding bypasses.
///
/// Zero-allocation fast path when `path` is already normalized.
fn normalize_path_cow(path: &str) -> Cow<'_, str> {
    if is_already_normalized_path(path) {
        return Cow::Borrowed(path);
    }

    let decoded = if path.as_bytes().contains(&b'%') {
        Cow::Owned(percent_decode_ascii(path))
    } else {
        Cow::Borrowed(path)
    };

    let mut segments: Vec<&str> = Vec::new();
    for seg in decoded.split('/') {
        match seg {
            "" | "." => continue,
            ".." => {
                segments.pop();
            }
            other => segments.push(other),
        }
    }

    let mut out = String::with_capacity(decoded.len() + 1);
    out.push('/');
    for (idx, seg) in segments.iter().enumerate() {
        if idx > 0 {
            out.push('/');
        }
        for ch in seg.chars() {
            out.push(ch.to_ascii_lowercase());
        }
    }
    Cow::Owned(out)
}

fn percent_decode_ascii(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                let decoded_byte = (hi << 4) | lo;
                // Decode printable ASCII bytes (including `/` = 0x2F and letters) so `%64ashboard`
                // and `%2Fdashboard` cannot evade prefix matching.
                if (0x20..=0x7E).contains(&decoded_byte) {
                    out.push(decoded_byte);
                    i += 3;
                    continue;
                }
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_target_url_unwraps_up_to_depth_limit_and_rejects_excessive_nesting() {
        // Depth == MAX_WRAPPER_SCHEME_DEPTH (8) unwraps cleanly.
        let at_limit = format!(
            "{}https://chase.com/uuid",
            "blob:".repeat(MAX_WRAPPER_SCHEME_DEPTH)
        );
        match parse_target_url(&at_limit) {
            ParsedTargetUrl::Network(parsed) => {
                let target = parsed.as_normalized_ref().expect("valid host");
                assert_eq!(target.host.as_ref(), "chase.com");
                assert_eq!(target.normalized_path.as_ref(), "/uuid");
            }
            other => panic!(
                "expected Network at exact depth limit, got {:?}",
                matches!(other, ParsedTargetUrl::SafeInternalPage)
            ),
        }

        // Depth == MAX_WRAPPER_SCHEME_DEPTH + 1 (9) fails closed with wrapper-depth-exceeded.
        let over_limit = format!(
            "{}https://example.com/uuid",
            "blob:".repeat(MAX_WRAPPER_SCHEME_DEPTH + 1)
        );
        assert!(matches!(
            parse_target_url(&over_limit),
            ParsedTargetUrl::InvalidOrUntrusted("wrapper-depth-exceeded")
        ));
    }

    #[test]
    fn parse_target_url_classifies_bare_about_blank_and_rejects_other_internal_or_opaque_urls() {
        assert!(matches!(
            parse_target_url("about:blank"),
            ParsedTargetUrl::SafeInternalPage
        ));
        assert!(matches!(
            parse_target_url("  ABOUT:BLANK "),
            ParsedTargetUrl::SafeInternalPage
        ));
        assert!(matches!(
            parse_target_url("prism://newtab"),
            ParsedTargetUrl::SafeInternalPage
        ));
        assert!(matches!(
            parse_target_url("PRISM://NEWTAB/"),
            ParsedTargetUrl::SafeInternalPage
        ));

        for invalid in [
            "",
            "   ",
            "blob:null/550e8400-e29b-41d4-a716-446655440000",
            "blob:about:blank",
            "blob:prism://newtab",
            "view-source:about:blank",
            "view-source:prism://newtab",
            "about:srcdoc",
            "data:text/html,hello",
            "javascript:alert(1)",
            "file:///etc/passwd",
            "prism://newtab?q=1",
            "prism://newtab/sub",
            "prism://settings/security",
            "prism://settings/ora-ai",
            "https://chase.com\\@example.com/",
            "https://example.com\n/evil",
        ] {
            assert!(
                matches!(
                    parse_target_url(invalid),
                    ParsedTargetUrl::InvalidOrUntrusted(_)
                ),
                "expected '{invalid:?}' to classify as InvalidOrUntrusted"
            );
        }
    }

    #[test]
    fn parse_target_url_extracts_filesystem_alt_path() {
        let ParsedTargetUrl::Network(parsed) =
            parse_target_url("filesystem:https://stripe.com/temporary/dashboard/payments")
        else {
            panic!("expected Network target for filesystem URL");
        };
        let target = parsed.as_normalized_ref().expect("valid host");
        assert_eq!(target.host.as_ref(), "stripe.com");
        assert_eq!(
            target.normalized_path.as_ref(),
            "/temporary/dashboard/payments"
        );
        assert_eq!(target.alt_filesystem_path(), Some("/dashboard/payments"));
    }

    #[test]
    fn precompiled_allowlist_hits_updates_and_performs_zero_recompilation_on_hot_path() {
        let mut policy = SecurityPolicyConfig::safe_default();
        policy.user_allowlist_domains = vec![
            "https://secure.chase.com/login".to_string(),
            "*.paypal.com".to_string(),
            // Overly broad wildcards must be rejected at compile time.
            "*".to_string(),
            "*.com".to_string(),
        ];

        let mut matcher = ZeroAiMatcher::with_policy(
            &["*.chase.com", "*.paypal.com", "*.stripe.com/dashboard*"],
            &policy,
        )
        .expect("compile matcher");

        assert_eq!(matcher.compiled_blocklist().len(), 3);
        assert_eq!(matcher.compiled_allowlist().len(), 2);
        assert_eq!(
            matcher.compiled_allowlist()[0].host_base(),
            "secure.chase.com"
        );
        assert!(!matcher.compiled_allowlist()[0].include_subdomains());
        assert_eq!(matcher.compiled_allowlist()[1].host_base(), "paypal.com");
        assert!(matcher.compiled_allowlist()[1].include_subdomains());

        // Hot-path evaluation MUST NOT re-invoke `compile_pattern`.
        let compiles_before = PATTERN_COMPILE_CALLS.load(Ordering::Relaxed);
        for _ in 0..200 {
            assert_eq!(
                matcher.evaluate_url("https://secure.chase.com/login", &policy),
                ZeroAiCheckResult::BypassedUserAllowlist {
                    matched_pattern: "*.chase.com".to_string(),
                    allowlist_rule: "https://secure.chase.com/login".to_string(),
                }
            );
            assert_eq!(
                matcher.evaluate_url_active("https://www.paypal.com/myaccount"),
                ZeroAiCheckResult::BypassedUserAllowlist {
                    matched_pattern: "*.paypal.com".to_string(),
                    allowlist_rule: "*.paypal.com".to_string(),
                }
            );
            assert!(matcher.is_blocked("https://stripe.com/dashboard/payments", &policy));
            assert!(matcher.is_blocked_active("https://secure.chase.com/transfers"));
            assert!(!matcher.is_blocked("https://example.com/docs", &policy));
        }
        let compiles_after = PATTERN_COMPILE_CALLS.load(Ordering::Relaxed);
        assert_eq!(
            compiles_before, compiles_after,
            "hot-path evaluate_url / is_blocked MUST perform zero rule recompilations"
        );

        // Updating policy recompiles allowlist once and immediately reflects removals/additions.
        policy.user_allowlist_domains = vec!["*.stripe.com/dashboard*".to_string()];
        matcher.update_policy(&policy);
        assert_eq!(matcher.compiled_allowlist().len(), 1);
        assert!(matcher.is_blocked("https://secure.chase.com/login", &policy));
        assert!(!matcher.is_blocked("https://stripe.com/dashboard/payouts", &policy));

        // Atomic reload preserves existing rules if blocklist contains an invalid pattern.
        assert!(matcher.reload(&["*"], &["*.chase.com"]).is_err());
        assert_eq!(matcher.compiled_blocklist().len(), 3);
        assert_eq!(matcher.compiled_allowlist().len(), 1);

        // Valid reload atomically swaps both blocklist and allowlist.
        matcher
            .reload(&["*.bank.example"], &["sandbox.bank.example"])
            .expect("valid reload");
        assert_eq!(matcher.compiled_blocklist().len(), 1);
        assert_eq!(matcher.compiled_allowlist().len(), 1);
        assert!(matcher.is_blocked_active("https://prod.bank.example/accounts"));
        assert!(!matcher.is_blocked_active("https://sandbox.bank.example/accounts"));
    }

    #[test]
    fn normalize_path_cow_zero_alloc_fast_path_matches_slow_path() {
        assert!(matches!(normalize_path_cow("/"), Cow::Borrowed("/")));
        assert!(matches!(
            normalize_path_cow("/dashboard/payments"),
            Cow::Borrowed("/dashboard/payments")
        ));
        assert_eq!(normalize_path_cow("/dashboard/"), "/dashboard");
        assert_eq!(
            normalize_path_cow("/DASHBOARD/Payments"),
            "/dashboard/payments"
        );
        assert_eq!(normalize_path_cow("/%64ashboard/a/../b"), "/dashboard/b");
    }
}
