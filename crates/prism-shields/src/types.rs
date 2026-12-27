//! Core public types and origin normalization for `prism-shields`.
//!
//! Public enum and struct layouts mirror `contracts/uniffi/prism_core.udl` 1:1.

use std::borrow::Cow;
use std::fmt;
use std::str::FromStr;

use serde::{Deserialize, Serialize};
use thiserror::Error;
use url::Url;

/// Per-origin Prism Shields protection level.
///
/// Mirrors `enum ShieldMode` in `contracts/uniffi/prism_core.udl` and
/// `prism_shields_control.mode` in `contracts/mcp/prism-mcp.schema.json`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ShieldMode {
    /// Default protection: block ads/trackers, strip tracking params, hide cosmetic ads & cookie banners.
    #[default]
    Standard,
    /// Strict protection: everything in `Standard` plus stricter third-party tracker/fingerprint blocking.
    Aggressive,
    /// Shields disabled for this origin: allow all requests without blocking, stripping, or injection.
    Paused,
}

impl ShieldMode {
    /// Canonical lowercase string matching MCP schema values.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Standard => "standard",
            Self::Aggressive => "aggressive",
            Self::Paused => "paused",
        }
    }
}

impl fmt::Display for ShieldMode {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl FromStr for ShieldMode {
    type Err = ShieldsError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s.trim().to_ascii_lowercase().as_str() {
            "standard" => Ok(Self::Standard),
            "aggressive" => Ok(Self::Aggressive),
            "paused" => Ok(Self::Paused),
            other => Err(ShieldsError::InvalidMode(other.to_string())),
        }
    }
}

/// Network request evaluation result returned synchronously to CEF `OnBeforeResourceLoad`.
///
/// Mirrors `dictionary ShieldDecision` in `contracts/uniffi/prism_core.udl`.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ShieldDecision {
    /// Whether the network request should be blocked.
    pub block: bool,
    /// Matched filter rule (when blocked or redirected by a rule).
    pub matched_rule: Option<String>,
    /// Cleaned/redirected URL (e.g., after stripping tracking query parameters).
    pub redirect_url: Option<String>,
}

impl ShieldDecision {
    /// Allow the request unmodified.
    #[must_use]
    pub const fn allow() -> Self {
        Self {
            block: false,
            matched_rule: None,
            redirect_url: None,
        }
    }

    /// Block the request with an optional rule label.
    #[must_use]
    pub fn blocked(matched_rule: Option<String>) -> Self {
        Self {
            block: true,
            matched_rule,
            redirect_url: None,
        }
    }

    /// Allow the request while redirecting to a cleaned URL (e.g. tracking parameters removed).
    #[must_use]
    pub fn redirect(redirect_url: String, matched_rule: Option<String>) -> Self {
        Self {
            block: false,
            matched_rule,
            redirect_url: Some(redirect_url),
        }
    }
}

/// Four-fold live-stream protection signals for YouTube (YouTube 4x Live-Stream Guard).
///
/// If **any** of the four flags is `true`, Prism Shields MUST bypass destructive ad-script
/// patching and allow live stream playback/manifest/heartbeat requests to prevent buffering stalls.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct YouTubeLiveContext {
    /// 1. Player `isLive` signal.
    pub is_live: bool,
    /// 2. `videoDetails.isLiveContent` signal.
    pub is_live_content: bool,
    /// 3. HLS `.m3u8` or DASH live manifest stream/request signal.
    pub is_hls_or_dash_manifest: bool,
    /// 4. Live stream `heartbeat` or live chat pulse signal.
    pub has_live_heartbeat: bool,
}

impl YouTubeLiveContext {
    /// Returns `true` if any of the 4 live-stream guard conditions is active.
    #[must_use]
    pub const fn is_protected_live_stream(&self) -> bool {
        self.is_live
            || self.is_live_content
            || self.is_hls_or_dash_manifest
            || self.has_live_heartbeat
    }

    /// Combines two contexts using logical OR across all 4 signals.
    #[must_use]
    pub const fn merge(self, other: Self) -> Self {
        Self {
            is_live: self.is_live || other.is_live,
            is_live_content: self.is_live_content || other.is_live_content,
            is_hls_or_dash_manifest: self.is_hls_or_dash_manifest || other.is_hls_or_dash_manifest,
            has_live_heartbeat: self.has_live_heartbeat || other.has_live_heartbeat,
        }
    }

    /// Lists the names of all triggered live-stream guard signals for diagnostics and tests.
    #[must_use]
    pub fn triggered_guards(&self) -> Vec<&'static str> {
        let mut guards = Vec::with_capacity(4);
        if self.is_live {
            guards.push("is_live");
        }
        if self.is_live_content {
            guards.push("is_live_content");
        }
        if self.is_hls_or_dash_manifest {
            guards.push("is_hls_or_dash_manifest");
        }
        if self.has_live_heartbeat {
            guards.push("has_live_heartbeat");
        }
        guards
    }
}

/// Cosmetic CSS selectors and scriptlet payload to inject on `OnLoadEnd`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CosmeticResources {
    /// CSS selectors to hide (merged from `adblock-rust` cosmetics and Cookie consent selectors).
    pub hide_selectors: Vec<String>,
    /// JavaScript scriptlet payload to inject (empty if paused or bypassed by 4x live guard).
    pub injected_script: String,
    /// Whether the Rust-layer YouTube 4x live-stream guard suppressed destructive scriptlets.
    pub live_guard_triggered: bool,
}

/// Errors produced by `prism-shields`.
#[derive(Debug, Error, PartialEq, Eq)]
pub enum ShieldsError {
    /// Invalid or unsupported shield mode string.
    #[error("invalid shield mode: {0}")]
    InvalidMode(String),
    /// Provided origin string could not be normalized to an HTTP(S) origin.
    #[error("invalid origin: {0}")]
    InvalidOrigin(String),
}

/// Normalizes a site origin or full URL into canonical `<scheme>://<host>[:<non-default-port>]`.
///
/// Examples:
/// - `"https://Example.COM:443/watch?v=1"` -> `Some("https://example.com")`
/// - `"http://localhost:8080/app"` -> `Some("http://localhost:8080")`
/// - `"YouTube.com"` -> `Some("https://youtube.com")`
/// - `"about:blank"` -> `None`
#[must_use]
pub fn normalize_origin(input: &str) -> Option<String> {
    let trimmed = input.trim();
    if trimmed.is_empty() {
        return None;
    }

    let parsed = if trimmed.contains("://") {
        Url::parse(trimmed).ok()?
    } else {
        // Reject non-HTTP schemes like `about:blank`, `data:...`, `javascript:...`, `file:...`.
        if let Some(colon_idx) = trimmed.find(':') {
            let after_colon = &trimmed[colon_idx + 1..];
            let port_part = after_colon
                .split(['/', '?', '#'])
                .next()
                .unwrap_or_default();
            if port_part.is_empty() || !port_part.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
        }
        let with_scheme = format!("https://{trimmed}");
        Url::parse(&with_scheme).ok()?
    };

    if !matches!(parsed.scheme(), "http" | "https") {
        return None;
    }
    parsed.host_str()?;

    let origin = parsed.origin().ascii_serialization();
    if origin == "null" {
        None
    } else {
        Some(origin)
    }
}

/// Fast-path origin extraction that avoids heap allocation for already-canonical lowercase URLs.
///
/// Falls back to [`normalize_origin`] when uppercase characters, ports, userinfo, IPv6,
/// or schemeless host inputs are present.
#[must_use]
pub(crate) fn extract_origin_fast(input: &str) -> Option<Cow<'_, str>> {
    let rest_offset = if input.starts_with("https://") {
        8
    } else if input.starts_with("http://") {
        7
    } else {
        return normalize_origin(input).map(Cow::Owned);
    };

    let after_scheme = &input[rest_offset..];
    let authority_len = after_scheme
        .find(['/', '?', '#'])
        .unwrap_or(after_scheme.len());
    let authority = &after_scheme[..authority_len];

    if !authority.is_empty()
        && authority
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'.' || b == b'-')
        && !authority.starts_with('.')
        && !authority.ends_with('.')
        && !authority.contains("..")
    {
        return Some(Cow::Borrowed(&input[..rest_offset + authority_len]));
    }

    normalize_origin(input).map(Cow::Owned)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shield_mode_parsing_and_serde() {
        assert_eq!("standard".parse::<ShieldMode>(), Ok(ShieldMode::Standard));
        assert_eq!(
            "AGGRESSIVE".parse::<ShieldMode>(),
            Ok(ShieldMode::Aggressive)
        );
        assert_eq!("  Paused ".parse::<ShieldMode>(), Ok(ShieldMode::Paused));
        assert!("unknown".parse::<ShieldMode>().is_err());

        let json = serde_json::to_string(&ShieldMode::Aggressive).expect("serialize mode");
        assert_eq!(json, "\"aggressive\"");
        let back: ShieldMode = serde_json::from_str(&json).expect("deserialize mode");
        assert_eq!(back, ShieldMode::Aggressive);
    }

    #[test]
    fn normalize_origin_handles_variants() {
        assert_eq!(
            normalize_origin("https://Example.COM:443/path?a=1#frag"),
            Some("https://example.com".to_string())
        );
        assert_eq!(
            normalize_origin("http://Example.com:80/"),
            Some("http://example.com".to_string())
        );
        assert_eq!(
            normalize_origin("http://localhost:8080/dashboard"),
            Some("http://localhost:8080".to_string())
        );
        assert_eq!(
            normalize_origin("YouTube.com/watch?v=123"),
            Some("https://youtube.com".to_string())
        );
        assert_eq!(
            normalize_origin("example.com:8443/test"),
            Some("https://example.com:8443".to_string())
        );
        assert_eq!(
            normalize_origin("http://[::1]:8080/live"),
            Some("http://[::1]:8080".to_string())
        );
        assert_eq!(normalize_origin("about:blank"), None);
        assert_eq!(normalize_origin("data:text/html,hello"), None);
        assert_eq!(normalize_origin(""), None);
    }

    #[test]
    fn fast_origin_matches_full_normalization() {
        let borrowed = extract_origin_fast("https://www.youtube.com/watch?v=abc").unwrap();
        assert!(matches!(borrowed, Cow::Borrowed("https://www.youtube.com")));

        let owned = extract_origin_fast("https://WWW.YouTube.com:443/watch?v=abc").unwrap();
        assert_eq!(owned.as_ref(), "https://www.youtube.com");
    }

    #[test]
    fn youtube_live_context_triggers_on_any_single_flag() {
        assert!(!YouTubeLiveContext::default().is_protected_live_stream());

        let c1 = YouTubeLiveContext {
            is_live: true,
            ..Default::default()
        };
        assert!(c1.is_protected_live_stream());
        assert_eq!(c1.triggered_guards(), vec!["is_live"]);

        let c2 = YouTubeLiveContext {
            is_live_content: true,
            ..Default::default()
        };
        assert!(c2.is_protected_live_stream());

        let c3 = YouTubeLiveContext {
            is_hls_or_dash_manifest: true,
            ..Default::default()
        };
        assert!(c3.is_protected_live_stream());

        let c4 = YouTubeLiveContext {
            has_live_heartbeat: true,
            ..Default::default()
        };
        assert!(c4.is_protected_live_stream());
    }
}
