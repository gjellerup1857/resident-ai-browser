use url::Url;

use crate::types::{GuardActionKind, GuardError, SecurityPolicyConfig, TargetKind};

/// Snapshot of the most recent source read by an agent session for stateful taint tracking.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TaintSourceRecord {
    pub pane: TargetKind,
    pub origin: String,
}

/// Evaluation result returned by `TaintTracker`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TaintAssessment {
    pub is_cross_origin_taint: bool,
    pub cross_origin: bool,
    pub cross_pane: bool,
    pub source_origin: Option<String>,
    pub target_origin: String,
    pub reason: Option<String>,
}

impl TaintAssessment {
    /// Converts a positive taint detection into `Err(GuardError::TaintCrossOrigin)` for callers
    /// that enforce hard rejection (such as MCP `ERR_TAINT_CROSS_ORIGIN`).
    pub fn into_result(self) -> Result<Self, GuardError> {
        if self.is_cross_origin_taint {
            Err(GuardError::TaintCrossOrigin {
                source_origin: self.source_origin,
                target_origin: self.target_origin,
                cross_pane: self.cross_pane,
            })
        } else {
            Ok(self)
        }
    }
}

/// Tracks cross-origin (`source_origin != target_origin`) and cross-pane (`MainTab <-> @sidepanel`)
/// untrusted data flow.
#[derive(Debug, Clone, Default)]
pub struct TaintTracker {
    recent_sources: Vec<TaintSourceRecord>,
}

impl TaintTracker {
    pub fn new() -> Self {
        Self::default()
    }

    /// Records that the agent read content from `(pane, url)` during the current session.
    pub fn record_read(&mut self, pane: TargetKind, url: &str) {
        let origin = canonical_origin(url);
        let entry = TaintSourceRecord { pane, origin };
        if !self.recent_sources.contains(&entry) {
            self.recent_sources.push(entry);
        }
    }

    /// Clears recorded session read sources (e.g., when a new user task begins).
    pub fn clear(&mut self) {
        self.recent_sources.clear();
    }

    /// Returns recorded session read sources (read-only).
    pub fn recent_sources(&self) -> &[TaintSourceRecord] {
        &self.recent_sources
    }

    /// Evaluates whether an action carries cross-origin or cross-pane taint.
    ///
    /// When `policy.cross_pane_taint_tracking_enabled == false`, taint detection is bypassed
    /// and `is_cross_origin_taint` is returned as `false`.
    #[allow(clippy::too_many_arguments)]
    pub fn evaluate_action_taint(
        &self,
        action_kind: GuardActionKind,
        target_url: &str,
        target_pane: TargetKind,
        explicit_source_origin: Option<&str>,
        explicit_source_pane: Option<TargetKind>,
        policy: &SecurityPolicyConfig,
    ) -> TaintAssessment {
        let target_origin = canonical_origin(target_url);

        if !policy.cross_pane_taint_tracking_enabled {
            return TaintAssessment {
                is_cross_origin_taint: false,
                cross_origin: false,
                cross_pane: false,
                source_origin: explicit_source_origin.map(canonical_origin),
                target_origin,
                reason: None,
            };
        }

        // Pure read/scroll actions do not transmit untrusted data into a target surface.
        if !action_kind.carries_data_flow() {
            return TaintAssessment {
                is_cross_origin_taint: false,
                cross_origin: false,
                cross_pane: false,
                source_origin: explicit_source_origin.map(canonical_origin),
                target_origin,
                reason: None,
            };
        }

        // 1. Check explicit `source_origin` / `source_pane` passed by the caller (e.g. `prism_act`).
        let mut cross_pane = explicit_source_pane.is_some_and(|src_pane| src_pane != target_pane);
        let mut cross_origin = false;
        let mut resolved_source_origin: Option<String> = None;

        if let Some(raw_src) = explicit_source_origin
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            // Support special pane markers like `@sidepanel` or `@main_tab` in `source_origin`.
            if raw_src.eq_ignore_ascii_case("@sidepanel")
                || raw_src.eq_ignore_ascii_case("sidepanel")
            {
                resolved_source_origin = Some("@sidepanel".to_string());
                if target_pane != TargetKind::SidePanel {
                    cross_pane = true;
                }
            } else if raw_src.eq_ignore_ascii_case("@main_tab")
                || raw_src.eq_ignore_ascii_case("@active_tab")
                || raw_src.eq_ignore_ascii_case("main_tab")
            {
                resolved_source_origin = Some("@main_tab".to_string());
                if target_pane != TargetKind::MainTab {
                    cross_pane = true;
                }
            } else {
                let norm_src = canonical_origin(raw_src);
                if norm_src != target_origin {
                    cross_origin = true;
                }
                resolved_source_origin = Some(norm_src);
            }
        }

        // 2. If no explicit taint triggered yet, check stateful session reads from other
        //    panes or origins (e.g., agent read `@sidepanel` then typed into `MainTab`).
        if !cross_origin && !cross_pane {
            for rec in &self.recent_sources {
                let pane_diff = rec.pane != target_pane;
                let origin_diff = rec.origin != target_origin;
                if pane_diff || origin_diff {
                    cross_pane = pane_diff;
                    cross_origin = origin_diff;
                    resolved_source_origin = Some(rec.origin.clone());
                    break;
                }
            }
        }

        let is_taint = cross_origin || cross_pane;
        let reason = if is_taint {
            match (cross_origin, cross_pane) {
                (true, true) => Some(format!(
                    "cross-origin and cross-pane data flow from {} to {} ({})",
                    resolved_source_origin.as_deref().unwrap_or("unknown"),
                    target_origin,
                    target_pane.as_str()
                )),
                (true, false) => Some(format!(
                    "cross-origin data flow from {} to {}",
                    resolved_source_origin.as_deref().unwrap_or("unknown"),
                    target_origin
                )),
                (false, true) => Some(format!(
                    "cross-pane data flow into {} ({})",
                    target_pane.as_str(),
                    target_origin
                )),
                (false, false) => None,
            }
        } else {
            None
        };

        TaintAssessment {
            is_cross_origin_taint: is_taint,
            cross_origin,
            cross_pane,
            source_origin: resolved_source_origin,
            target_origin,
            reason,
        }
    }

    /// Strict enforcement helper: returns `Err(GuardError::TaintCrossOrigin)` whenever taint is detected.
    #[allow(clippy::too_many_arguments)]
    pub fn enforce_action_taint(
        &self,
        action_kind: GuardActionKind,
        target_url: &str,
        target_pane: TargetKind,
        explicit_source_origin: Option<&str>,
        explicit_source_pane: Option<TargetKind>,
        policy: &SecurityPolicyConfig,
    ) -> Result<TaintAssessment, GuardError> {
        self.evaluate_action_taint(
            action_kind,
            target_url,
            target_pane,
            explicit_source_origin,
            explicit_source_pane,
            policy,
        )
        .into_result()
    }
}

/// Normalizes a URL or origin string into canonical RFC 6454 origin (`scheme://host[:port]`).
/// Falls back to an opaque marker for non-parseable values so fail-closed comparison still triggers taint.
pub fn canonical_origin(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return "opaque:empty".to_string();
    }

    let parsed = Url::parse(trimmed).or_else(|_| {
        if !trimmed.contains("://") && !trimmed.contains(char::is_whitespace) {
            Url::parse(&format!("https://{trimmed}"))
        } else {
            Err(url::ParseError::RelativeUrlWithoutBase)
        }
    });

    match parsed {
        Ok(url) => {
            let origin = url.origin();
            if origin.is_tuple() {
                // Normalize trailing dot on host to prevent `bank.com.` vs `bank.com` bypasses.
                let scheme = url.scheme().to_ascii_lowercase();
                let host = url
                    .host_str()
                    .unwrap_or_default()
                    .trim_end_matches('.')
                    .to_ascii_lowercase();
                match url.port() {
                    Some(port) => format!("{scheme}://{host}:{port}"),
                    None => format!("{scheme}://{host}"),
                }
            } else {
                format!("opaque:{}", trimmed.to_ascii_lowercase())
            }
        }
        Err(_) => format!("opaque:{}", trimmed.to_ascii_lowercase()),
    }
}
