use std::collections::VecDeque;

use url::Url;

use crate::types::{GuardActionKind, GuardError, SecurityPolicyConfig, TargetKind};

/// Default upper bound on tracked session taint read sources to prevent unbounded memory growth
/// under long-running, high-frequency MCP sessions.
pub const DEFAULT_MAX_TAINT_RECORDS: usize = 512;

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
/// untrusted data flow using a bounded, recency-ordered ring buffer.
#[derive(Debug, Clone)]
pub struct TaintTracker {
    recent_sources: VecDeque<TaintSourceRecord>,
    max_records: usize,
}

impl Default for TaintTracker {
    fn default() -> Self {
        Self::new()
    }
}

impl TaintTracker {
    /// Creates a `TaintTracker` with the default capacity limit ([`DEFAULT_MAX_TAINT_RECORDS`]).
    pub fn new() -> Self {
        Self::with_max_records(DEFAULT_MAX_TAINT_RECORDS)
    }

    /// Creates a `TaintTracker` bounded to at most `max_records` distinct `(pane, origin)` entries
    /// (clamped to `>= 1` so stateful taint tracking can never be silently disabled).
    pub fn with_max_records(max_records: usize) -> Self {
        let bounded = max_records.max(1);
        Self {
            recent_sources: VecDeque::with_capacity(bounded.min(64)),
            max_records: bounded,
        }
    }

    /// Returns the configured maximum number of tracked source records.
    pub const fn max_records(&self) -> usize {
        self.max_records
    }

    /// Returns the current number of tracked source records.
    pub fn len(&self) -> usize {
        self.recent_sources.len()
    }

    /// Returns `true` if no read sources are currently recorded.
    pub fn is_empty(&self) -> bool {
        self.recent_sources.is_empty()
    }

    /// Records that the agent read content from `(pane, url)` during the current session.
    ///
    /// - Duplicate `(pane, origin)` records are refreshed to the most-recent tail position without
    ///   increasing memory usage.
    /// - When full (`len >= max_records`), the oldest entry at the front is evicted first.
    pub fn record_read(&mut self, pane: TargetKind, url: &str) {
        let origin = canonical_origin(url);
        let entry = TaintSourceRecord { pane, origin };

        if let Some(existing_idx) = self.recent_sources.iter().position(|rec| rec == &entry) {
            if existing_idx + 1 != self.recent_sources.len() {
                if let Some(existing) = self.recent_sources.remove(existing_idx) {
                    self.recent_sources.push_back(existing);
                }
                self.recent_sources.make_contiguous();
            }
            return;
        }

        while self.recent_sources.len() >= self.max_records {
            self.recent_sources.pop_front();
        }
        self.recent_sources.push_back(entry);
        self.recent_sources.make_contiguous();
    }

    /// Clears recorded session read sources (e.g., when a new user task begins).
    pub fn clear(&mut self) {
        self.recent_sources.clear();
    }

    /// Returns recorded session read sources in oldest-to-most-recent order (read-only).
    pub fn recent_sources(&self) -> &[TaintSourceRecord] {
        let (head, tail) = self.recent_sources.as_slices();
        debug_assert!(
            tail.is_empty(),
            "TaintTracker maintains a contiguous VecDeque slice after every mutation"
        );
        head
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_tracker_uses_bounded_capacity_and_clamps_zero() {
        let default_tracker = TaintTracker::default();
        assert_eq!(default_tracker.max_records(), DEFAULT_MAX_TAINT_RECORDS);
        assert_eq!(default_tracker.max_records(), 512);
        assert!(default_tracker.is_empty());

        let min_tracker = TaintTracker::with_max_records(0);
        assert_eq!(min_tracker.max_records(), 1);
    }

    #[test]
    fn evicts_oldest_records_and_refreshes_duplicates_without_unbounded_growth() {
        let mut tracker = TaintTracker::with_max_records(3);

        tracker.record_read(TargetKind::MainTab, "https://a.example.com/1");
        tracker.record_read(TargetKind::MainTab, "https://b.example.com/2");
        tracker.record_read(TargetKind::SidePanel, "https://c.example.com/3");
        assert_eq!(tracker.len(), 3);

        // Re-reading an existing `(pane, origin)` refreshes it to the tail without growing.
        tracker.record_read(TargetKind::MainTab, "https://a.example.com/other-path");
        assert_eq!(tracker.len(), 3);
        let origins: Vec<&str> = tracker
            .recent_sources()
            .iter()
            .map(|r| r.origin.as_str())
            .collect();
        assert_eq!(
            origins,
            vec![
                "https://b.example.com",
                "https://c.example.com",
                "https://a.example.com"
            ]
        );

        // Adding a 4th distinct source evicts the oldest (`b.example.com`), keeping `a.example.com`.
        tracker.record_read(TargetKind::MainTab, "https://d.example.com/4");
        assert_eq!(tracker.len(), 3);
        let origins_after: Vec<&str> = tracker
            .recent_sources()
            .iter()
            .map(|r| r.origin.as_str())
            .collect();
        assert_eq!(
            origins_after,
            vec![
                "https://c.example.com",
                "https://a.example.com",
                "https://d.example.com"
            ]
        );

        // Stress test: 2,000 unique origins MUST remain strictly bounded to `max_records`.
        let mut stress = TaintTracker::with_max_records(64);
        for i in 0..2_000usize {
            stress.record_read(
                if i % 2 == 0 {
                    TargetKind::MainTab
                } else {
                    TargetKind::SidePanel
                },
                &format!("https://site-{i}.example.test/page"),
            );
            assert!(stress.len() <= 64);
        }
        assert_eq!(stress.len(), 64);
        assert_eq!(stress.recent_sources().len(), 64);
        assert_eq!(
            stress.recent_sources().first().unwrap().origin,
            "https://site-1936.example.test"
        );
        assert_eq!(
            stress.recent_sources().last().unwrap().origin,
            "https://site-1999.example.test"
        );

        // Cross-origin taint detection continues to work cleanly after wrap-around eviction.
        let policy = SecurityPolicyConfig::safe_default();
        let assessment = stress.evaluate_action_taint(
            GuardActionKind::Type,
            "https://destination.example.org/form",
            TargetKind::MainTab,
            None,
            None,
            &policy,
        );
        assert!(assessment.is_cross_origin_taint);
    }
}
