use url::Url;

use crate::types::{GuardError, SecurityPolicyConfig};

/// Compiled domain + optional path-prefix pattern for Zero-AI matching.
#[derive(Debug, Clone, PartialEq, Eq)]
struct CompiledPattern {
    raw: String,
    host_base: String,
    include_subdomains: bool,
    path_rule: Option<PathRule>,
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
#[derive(Debug, Clone)]
pub struct ZeroAiMatcher {
    patterns: Vec<CompiledPattern>,
}

impl ZeroAiMatcher {
    /// Compiles a list of Zero-AI domain patterns (such as `[zero_ai_domains].patterns`).
    pub fn new<S: AsRef<str>>(raw_patterns: &[S]) -> Result<Self, GuardError> {
        let mut patterns = Vec::with_capacity(raw_patterns.len());
        for raw in raw_patterns {
            let compiled = compile_pattern(raw.as_ref(), false)?;
            patterns.push(compiled);
        }
        Ok(Self { patterns })
    }

    /// Returns the number of compiled Zero-AI patterns.
    pub fn len(&self) -> usize {
        self.patterns.len()
    }

    /// Returns true if no patterns are loaded.
    pub fn is_empty(&self) -> bool {
        self.patterns.is_empty()
    }

    /// Checks whether `raw_url` matches any built-in Zero-AI pattern, ignoring policy overrides.
    /// Returns the first matched pattern string if matched.
    pub fn match_raw_url(&self, raw_url: &str) -> Option<&str> {
        let parsed = parse_target_url(raw_url)?;
        for pat in &self.patterns {
            if pat.matches(&parsed.host, &parsed.normalized_path) {
                return Some(pat.raw.as_str());
            }
        }
        None
    }

    /// Evaluates `raw_url` under the active `SecurityPolicyConfig`
    /// (`zero_ai_domains_enabled` and `user_allowlist_domains`).
    pub fn evaluate_url(&self, raw_url: &str, policy: &SecurityPolicyConfig) -> ZeroAiCheckResult {
        let Some(parsed) = parse_target_url(raw_url) else {
            return ZeroAiCheckResult::Allowed;
        };

        let Some(matched_pattern) = self
            .patterns
            .iter()
            .find(|pat| pat.matches(&parsed.host, &parsed.normalized_path))
            .map(|pat| pat.raw.clone())
        else {
            return ZeroAiCheckResult::Allowed;
        };

        if !policy.zero_ai_domains_enabled {
            return ZeroAiCheckResult::BypassedPolicyDisabled { matched_pattern };
        }

        for allow_raw in &policy.user_allowlist_domains {
            // Reject overly broad wildcards (e.g. "*", "*.*") inside allowlists so users
            // cannot accidentally disable the entire Zero-AI shield via allowlist typos.
            if let Ok(allow_pat) = compile_pattern(allow_raw, true) {
                if allow_pat.matches(&parsed.host, &parsed.normalized_path) {
                    return ZeroAiCheckResult::BypassedUserAllowlist {
                        matched_pattern,
                        allowlist_rule: allow_pat.raw,
                    };
                }
            }
        }

        ZeroAiCheckResult::Blocked { matched_pattern }
    }

    /// Convenience helper returning `true` iff the URL must be hard-blocked under `policy`.
    pub fn is_blocked(&self, raw_url: &str, policy: &SecurityPolicyConfig) -> bool {
        self.evaluate_url(raw_url, policy).is_blocked()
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

struct NormalizedTarget {
    host: String,
    normalized_path: String,
}

impl CompiledPattern {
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

fn compile_pattern(raw: &str, reject_broad_wildcard: bool) -> Result<CompiledPattern, GuardError> {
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
            let mut normalized = normalize_path(prefix_raw);
            if normalized.is_empty() || normalized == "/" {
                None
            } else {
                if keep_trailing_slash && !normalized.ends_with('/') {
                    normalized.push('/');
                }
                Some(PathRule::Prefix(normalized))
            }
        } else {
            let normalized = normalize_path(p);
            let trimmed_slash = normalized.trim_end_matches('/').to_string();
            if trimmed_slash.is_empty() {
                None
            } else {
                Some(PathRule::Segment(trimmed_slash))
            }
        }
    });

    Ok(CompiledPattern {
        raw: trimmed.to_string(),
        host_base,
        include_subdomains,
        path_rule,
    })
}

/// Parses a URL (or bare `host/path` without scheme) into normalized lowercase host + decoded path.
fn parse_target_url(raw_url: &str) -> Option<NormalizedTarget> {
    let trimmed = raw_url.trim();
    if trimmed.is_empty() {
        return None;
    }

    // Non-network browser internal schemes never match Zero-AI domains.
    let lower_prefix = trimmed.to_ascii_lowercase();
    for ignored in [
        "about:",
        "data:",
        "javascript:",
        "blob:",
        "file:",
        "chrome:",
    ] {
        if lower_prefix.starts_with(ignored) {
            return None;
        }
    }

    let parsed = match Url::parse(trimmed) {
        Ok(u) => u,
        Err(_) => {
            // Fallback for bare domain inputs like `chase.com/login` so callers omitting scheme
            // cannot bypass Zero-AI matching.
            if !trimmed.contains("://") && !trimmed.contains(char::is_whitespace) {
                Url::parse(&format!("https://{trimmed}")).ok()?
            } else {
                return None;
            }
        }
    };

    let host_raw = parsed.host_str()?;
    let host = host_raw.trim_end_matches('.').to_ascii_lowercase();
    if host.is_empty() {
        return None;
    }

    let normalized_path = normalize_path(parsed.path());

    Some(NormalizedTarget {
        host,
        normalized_path,
    })
}

/// Extracts a normalized lowercase hostname from a URL string for display and audit logging.
pub(crate) fn extract_normalized_domain(raw_url: &str) -> String {
    parse_target_url(raw_url)
        .map(|t| t.host)
        .unwrap_or_else(|| raw_url.trim().to_string())
}

/// Percent-decodes safe ASCII characters, collapses consecutive slashes, resolves `.` / `..`,
/// and lowercases ASCII characters to defeat path-casing and encoding bypasses.
fn normalize_path(path: &str) -> String {
    let decoded = percent_decode_ascii(path);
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
        out.push_str(&seg.to_ascii_lowercase());
    }
    out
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
