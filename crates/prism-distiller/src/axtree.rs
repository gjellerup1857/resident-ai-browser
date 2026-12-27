//! Viewport-Scoped Interactive AXTree distiller with revision locking and Delta Diffing.
//!
//! Parses Chrome CDP `Accessibility.getFullAXTree` JSON (and simplified DOM node inputs),
//! filters out ignored/invisible/out-of-viewport/non-semantic noise, assigns compact short
//! integer `node_id`s (`1, 2, 3...`), formats ultra-low-token text, maintains per-target
//! monotonic `axtree_rev` revision locks, and computes `+` / `~` / `-` deltas against
//! prior snapshots.

use std::collections::{HashMap, HashSet, VecDeque};

use serde::{Deserialize, Serialize};

use crate::error::{clamp_max_tokens, DistillerError, DEFAULT_MAX_TOKENS};
use crate::tokens::truncate_to_tokens;

/// Axis-aligned bounding rectangle in CSS pixels.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct ViewportRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl ViewportRect {
    /// Creates a new `ViewportRect`.
    pub const fn new(x: f64, y: f64, width: f64, height: f64) -> Self {
        Self {
            x,
            y,
            width,
            height,
        }
    }

    /// Standard desktop viewport (`1440x900` at origin `0,0`).
    pub const fn default_desktop() -> Self {
        Self::new(0.0, 0.0, 1440.0, 900.0)
    }

    /// Returns `true` if the rectangle has positive area.
    #[inline]
    pub fn is_non_empty(&self) -> bool {
        self.width > 0.0 && self.height > 0.0
    }

    /// Returns `true` if `self` has non-zero intersection with `other`.
    #[inline]
    pub fn intersects(&self, other: &Self) -> bool {
        if !self.is_non_empty() || !other.is_non_empty() {
            return false;
        }
        let self_right = self.x + self.width;
        let self_bottom = self.y + self.height;
        let other_right = other.x + other.width;
        let other_bottom = other.y + other.height;

        self.x < other_right
            && self_right > other.x
            && self.y < other_bottom
            && self_bottom > other.y
    }
}

/// Optional supplemental DOM metadata keyed by `backendDOMNodeId` (e.g. from `DOMSnapshot.captureSnapshot`).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct SupplementalDomNode {
    pub bounds: Option<ViewportRect>,
    pub input_type: Option<String>,
    pub http_method_hint: Option<String>,
    pub hidden: Option<bool>,
}

/// Distilled node stored for reverse lookup by `prism-guard` and `prism-core`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DistilledNode {
    pub node_id: u32,
    pub backend_node_id: Option<i64>,
    pub role: String,
    pub label: String,
    pub value: Option<String>,
    pub input_type: Option<String>,
    pub http_method_hint: Option<String>,
    pub bounds: Option<ViewportRect>,
    pub is_interactive: bool,
    pub disabled: bool,
    pub checked: Option<String>,
    pub expanded: Option<bool>,
    pub url: Option<String>,
}

impl DistilledNode {
    /// Returns `true` if the visible/semantic state of the node differs from `other`
    /// (ignoring volatile `node_id` / sub-pixel layout jitter).
    fn semantic_differs_from(&self, other: &Self) -> bool {
        self.role != other.role
            || self.label != other.label
            || self.value != other.value
            || self.input_type != other.input_type
            || self.http_method_hint != other.http_method_hint
            || self.is_interactive != other.is_interactive
            || self.disabled != other.disabled
            || self.checked != other.checked
            || self.expanded != other.expanded
            || self.url != other.url
    }

    /// Formats the node as a compact ultra-low-token line (e.g. `[1] button "Checkout"`).
    pub fn format_compact(&self) -> String {
        let mut out = format!("[{}] {}", self.node_id, self.role);

        if !self.label.is_empty() {
            out.push_str(" \"");
            push_escaped_inline(&mut out, &self.label, 100);
            out.push('"');
        }

        if let Some(input_type) = &self.input_type {
            if !input_type.is_empty() {
                out.push_str(" type=");
                out.push_str(input_type);
            }
        }

        if let Some(value) = &self.value {
            if !value.is_empty() {
                let masked = is_sensitive_input_type(self.input_type.as_deref());
                out.push_str(" value=\"");
                if masked {
                    out.push_str("[MASKED]");
                } else {
                    push_escaped_inline(&mut out, value, 80);
                }
                out.push('"');
            }
        }

        if let Some(method) = &self.http_method_hint {
            if !method.is_empty() {
                out.push_str(" method=");
                out.push_str(method);
            }
        }

        if let Some(checked) = &self.checked {
            if !checked.is_empty() {
                out.push_str(" checked=");
                out.push_str(checked);
            }
        }

        if let Some(expanded) = self.expanded {
            out.push_str(if expanded {
                " expanded=true"
            } else {
                " expanded=false"
            });
        }

        if self.disabled {
            out.push_str(" disabled");
        }

        out
    }
}

/// Structured delta diff between a historical snapshot and the current snapshot.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct AxTreeDelta {
    pub base_rev: u64,
    pub added: Vec<DistilledNode>,
    pub modified: Vec<DistilledNode>,
    pub removed: Vec<DistilledNode>,
}

/// Options controlling AXTree distillation and delta computation.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AxTreeDistillRequest {
    pub target_id: String,
    pub viewport: ViewportRect,
    pub delta_since_rev: Option<u64>,
    pub max_tokens: u32,
}

impl AxTreeDistillRequest {
    /// Creates a request with standard desktop viewport and default `max_tokens` (`2048`).
    pub fn new(target_id: impl Into<String>, viewport: ViewportRect) -> Self {
        Self {
            target_id: target_id.into(),
            viewport,
            delta_since_rev: None,
            max_tokens: DEFAULT_MAX_TOKENS,
        }
    }

    pub fn with_delta_since(mut self, rev: Option<u64>) -> Self {
        self.delta_since_rev = rev;
        self
    }

    pub fn with_max_tokens(mut self, max_tokens: u32) -> Self {
        self.max_tokens = max_tokens;
        self
    }
}

/// Output produced by [`AxTreeDistiller`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AxTreeOutput {
    pub target_id: String,
    pub axtree_rev: u64,
    pub content: String,
    pub estimated_tokens: u32,
    pub is_delta: bool,
    pub truncated: bool,
    pub nodes: Vec<DistilledNode>,
    pub delta: Option<AxTreeDelta>,
    pub raw_node_count: usize,
    pub retained_node_count: usize,
}

// ============================================================================
// Chrome CDP `Accessibility.getFullAXTree` input types
// ============================================================================

/// Root payload of Chrome CDP `Accessibility.getFullAXTree`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct CdpAxTree {
    #[serde(default)]
    pub nodes: Vec<CdpAxNode>,
}

/// Single node inside Chrome CDP `Accessibility.getFullAXTree`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct CdpAxNode {
    #[serde(rename = "nodeId", default)]
    pub node_id: String,
    #[serde(default)]
    pub ignored: bool,
    #[serde(rename = "ignoredReasons", default)]
    pub ignored_reasons: Vec<serde_json::Value>,
    #[serde(default)]
    pub role: Option<CdpAxValue>,
    #[serde(rename = "chromeRole", default)]
    pub chrome_role: Option<CdpAxValue>,
    #[serde(default)]
    pub name: Option<CdpAxValue>,
    #[serde(default)]
    pub description: Option<CdpAxValue>,
    #[serde(default)]
    pub value: Option<CdpAxValue>,
    #[serde(default)]
    pub properties: Vec<CdpAxProperty>,
    #[serde(rename = "parentId", default)]
    pub parent_id: Option<String>,
    #[serde(rename = "childIds", default)]
    pub child_ids: Vec<String>,
    #[serde(rename = "backendDOMNodeId", alias = "backend_node_id", default)]
    pub backend_dom_node_id: Option<i64>,
    #[serde(rename = "frameId", default)]
    pub frame_id: Option<String>,
    #[serde(alias = "boundingBox", default)]
    pub bounds: Option<ViewportRect>,
}

/// CDP `AXValue` wrapper (`{ "type": "...", "value": ... }`) or bare JSON value.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(untagged)]
pub enum CdpAxValue {
    Typed {
        #[serde(rename = "type", default)]
        value_type: Option<String>,
        #[serde(default)]
        value: serde_json::Value,
    },
    Bare(serde_json::Value),
}

impl CdpAxValue {
    pub fn as_str_value(&self) -> Option<String> {
        let v = match self {
            CdpAxValue::Typed { value, .. } => value,
            CdpAxValue::Bare(v) => v,
        };
        match v {
            serde_json::Value::String(s) => Some(s.clone()),
            serde_json::Value::Number(n) => Some(n.to_string()),
            serde_json::Value::Bool(b) => Some(b.to_string()),
            _ => None,
        }
    }

    pub fn as_bool_value(&self) -> Option<bool> {
        let v = match self {
            CdpAxValue::Typed { value, .. } => value,
            CdpAxValue::Bare(v) => v,
        };
        match v {
            serde_json::Value::Bool(b) => Some(*b),
            serde_json::Value::String(s) if s.eq_ignore_ascii_case("true") => Some(true),
            serde_json::Value::String(s) if s.eq_ignore_ascii_case("false") => Some(false),
            _ => None,
        }
    }
}

/// CDP `AXProperty` entry (`{ "name": "...", "value": AXValue }`).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CdpAxProperty {
    pub name: String,
    pub value: CdpAxValue,
}

/// Simplified DOM node input for callers that supply pre-extracted DOM elements instead of raw CDP AXTree.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct DomNodeInput {
    pub backend_node_id: Option<i64>,
    pub tag: String,
    pub role: Option<String>,
    pub label: String,
    pub value: Option<String>,
    pub input_type: Option<String>,
    pub autocomplete: Option<String>,
    pub http_method_hint: Option<String>,
    pub bounds: Option<ViewportRect>,
    pub visible: bool,
    pub disabled: bool,
    pub checked: Option<String>,
    pub expanded: Option<bool>,
    pub url: Option<String>,
}

// ============================================================================
// Internal snapshot & stateful distiller with revision lock + delta diffing
// ============================================================================

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
enum StableNodeKey {
    Backend(i64),
    Semantic {
        role: String,
        label: String,
        occurrence: u32,
    },
}

#[derive(Debug, Clone)]
struct CandidateNode {
    backend_node_id: Option<i64>,
    role: String,
    label: String,
    value: Option<String>,
    input_type: Option<String>,
    http_method_hint: Option<String>,
    bounds: Option<ViewportRect>,
    is_interactive: bool,
    disabled: bool,
    checked: Option<String>,
    expanded: Option<bool>,
    url: Option<String>,
}

#[derive(Debug, Clone)]
struct SnapshotEntry {
    key: StableNodeKey,
    node: DistilledNode,
}

#[derive(Debug, Clone)]
struct TargetSnapshot {
    rev: u64,
    entries: Vec<SnapshotEntry>,
    by_node_id: HashMap<u32, usize>,
    max_node_id: u32,
}

#[derive(Debug, Default)]
struct TargetState {
    current_rev: u64,
    history: VecDeque<TargetSnapshot>,
}

/// Stateful Viewport-Scoped AXTree distiller maintaining per-target revision locks and delta history.
#[derive(Debug)]
pub struct AxTreeDistiller {
    targets: HashMap<String, TargetState>,
    max_history_revs: usize,
}

impl Default for AxTreeDistiller {
    fn default() -> Self {
        Self::new()
    }
}

impl AxTreeDistiller {
    /// Default number of historical revisions retained per target for Delta Diffing.
    pub const DEFAULT_HISTORY_LIMIT: usize = 16;

    /// Creates a new `AxTreeDistiller` with default history limit (`16`).
    pub fn new() -> Self {
        Self {
            targets: HashMap::new(),
            max_history_revs: Self::DEFAULT_HISTORY_LIMIT,
        }
    }

    /// Creates a new `AxTreeDistiller` with a custom per-target history depth (minimum `1`).
    pub fn with_history_limit(limit: usize) -> Self {
        Self {
            targets: HashMap::new(),
            max_history_revs: limit.max(1),
        }
    }

    /// Returns the current `axtree_rev` for `target_id`, if any snapshot has been distilled.
    pub fn current_rev(&self, target_id: &str) -> Option<u64> {
        self.targets
            .get(target_id)
            .filter(|s| s.current_rev > 0)
            .map(|s| s.current_rev)
    }

    /// Removes all stored snapshots for `target_id` (e.g., when a tab or `@sidepanel` closes).
    pub fn clear_target(&mut self, target_id: &str) {
        self.targets.remove(target_id);
    }

    /// Advances `axtree_rev` for `target_id` without installing new nodes, immediately invalidating
    /// any outstanding revision lock when the page begins mutating or navigating.
    pub fn invalidate_target(&mut self, target_id: &str) -> Option<u64> {
        let state = self.targets.get_mut(target_id)?;
        state.current_rev += 1;
        state.history.push_back(TargetSnapshot {
            rev: state.current_rev,
            entries: Vec::new(),
            by_node_id: HashMap::new(),
            max_node_id: 0,
        });
        while state.history.len() > self.max_history_revs {
            state.history.pop_front();
        }
        Some(state.current_rev)
    }

    /// Resolves `node_id` for `target_id` under strict `expected_rev` revision locking.
    ///
    /// Returns [`DistillerError::StaleAxTreeRev`] if `expected_rev` does not match the latest
    /// `axtree_rev` for `target_id`.
    pub fn resolve_node(
        &self,
        target_id: &str,
        expected_rev: u64,
        node_id: u32,
    ) -> Result<&DistilledNode, DistillerError> {
        let state = self
            .targets
            .get(target_id)
            .ok_or_else(|| DistillerError::TargetNotFound {
                target_id: target_id.to_string(),
            })?;

        if state.current_rev != expected_rev {
            return Err(DistillerError::StaleAxTreeRev {
                expected: expected_rev,
                current: state.current_rev,
            });
        }

        let current_snap = state
            .history
            .back()
            .filter(|s| s.rev == state.current_rev)
            .ok_or_else(|| DistillerError::TargetNotFound {
                target_id: target_id.to_string(),
            })?;

        current_snap
            .by_node_id
            .get(&node_id)
            .and_then(|&idx| current_snap.entries.get(idx))
            .map(|e| &e.node)
            .ok_or_else(|| DistillerError::NodeNotFound {
                target_id: target_id.to_string(),
                rev: state.current_rev,
                node_id,
            })
    }

    /// Parses raw Chrome CDP `Accessibility.getFullAXTree` JSON and distills it.
    pub fn distill_cdp_json(
        &mut self,
        raw_json: &str,
        req: &AxTreeDistillRequest,
    ) -> Result<AxTreeOutput, DistillerError> {
        self.distill_cdp_json_with_dom_hints(raw_json, req, &HashMap::new())
    }

    /// Parses raw Chrome CDP `Accessibility.getFullAXTree` JSON merged with supplemental DOM hints
    /// (e.g., bounding boxes, `input type`, `form method` from `DOMSnapshot.captureSnapshot`).
    pub fn distill_cdp_json_with_dom_hints(
        &mut self,
        raw_json: &str,
        req: &AxTreeDistillRequest,
        dom_hints: &HashMap<i64, SupplementalDomNode>,
    ) -> Result<AxTreeOutput, DistillerError> {
        let tree: CdpAxTree = serde_json::from_str(raw_json)
            .map_err(|e| DistillerError::InvalidCdpPayload(e.to_string()))?;
        Ok(self.distill_cdp_tree_with_dom_hints(&tree, req, dom_hints))
    }

    /// Distills a pre-parsed [`CdpAxTree`].
    pub fn distill_cdp_tree(
        &mut self,
        tree: &CdpAxTree,
        req: &AxTreeDistillRequest,
    ) -> AxTreeOutput {
        self.distill_cdp_tree_with_dom_hints(tree, req, &HashMap::new())
    }

    /// Distills a pre-parsed [`CdpAxTree`] merged with supplemental DOM hints.
    pub fn distill_cdp_tree_with_dom_hints(
        &mut self,
        tree: &CdpAxTree,
        req: &AxTreeDistillRequest,
        dom_hints: &HashMap<i64, SupplementalDomNode>,
    ) -> AxTreeOutput {
        let raw_node_count = tree.nodes.len();
        let candidates = extract_cdp_candidates(tree, req.viewport, dom_hints);
        self.commit_candidates(raw_node_count, candidates, req)
    }

    /// Distills simplified [`DomNodeInput`] elements into the same compact AXTree format & revision store.
    pub fn distill_dom_nodes(
        &mut self,
        nodes: &[DomNodeInput],
        req: &AxTreeDistillRequest,
    ) -> AxTreeOutput {
        let raw_node_count = nodes.len();
        let candidates = extract_dom_candidates(nodes, req.viewport);
        self.commit_candidates(raw_node_count, candidates, req)
    }

    fn commit_candidates(
        &mut self,
        raw_node_count: usize,
        candidates: Vec<CandidateNode>,
        req: &AxTreeDistillRequest,
    ) -> AxTreeOutput {
        let effective_max_tokens = clamp_max_tokens(req.max_tokens);
        let state = self.targets.entry(req.target_id.clone()).or_default();

        // Look up requested base snapshot for Delta Diffing.
        // Fall back to full output (`is_delta = false`) if missing or empty.
        let prev_snapshot = req.delta_since_rev.and_then(|prev_rev| {
            state
                .history
                .iter()
                .find(|s| s.rev == prev_rev && !s.entries.is_empty())
                .cloned()
        });

        state.current_rev += 1;
        let new_rev = state.current_rev;

        // Assign deterministic stable keys to candidates.
        let keyed_candidates = assign_stable_keys(candidates);

        let (entries, by_node_id, max_node_id, raw_content, is_delta, delta_opt) =
            if let Some(prev) = prev_snapshot {
                build_delta_snapshot(&prev, keyed_candidates)
            } else {
                build_full_snapshot(keyed_candidates)
            };

        let (content, estimated_tokens, truncated) =
            truncate_to_tokens(&raw_content, effective_max_tokens);

        let nodes: Vec<DistilledNode> = entries.iter().map(|e| e.node.clone()).collect();
        let retained_node_count = nodes.len();

        state.history.push_back(TargetSnapshot {
            rev: new_rev,
            entries,
            by_node_id,
            max_node_id,
        });
        while state.history.len() > self.max_history_revs {
            state.history.pop_front();
        }

        AxTreeOutput {
            target_id: req.target_id.clone(),
            axtree_rev: new_rev,
            content,
            estimated_tokens,
            is_delta,
            truncated,
            nodes,
            delta: delta_opt,
            raw_node_count,
            retained_node_count,
        }
    }
}

// ============================================================================
// Snapshot construction & Delta Diffing
// ============================================================================

fn assign_stable_keys(candidates: Vec<CandidateNode>) -> Vec<(StableNodeKey, CandidateNode)> {
    let mut seen_backends: HashSet<i64> = HashSet::new();
    let mut semantic_counts: HashMap<(String, String), u32> = HashMap::new();
    let mut out = Vec::with_capacity(candidates.len());

    for cand in candidates {
        let key = if let Some(bid) = cand.backend_node_id {
            if seen_backends.insert(bid) {
                StableNodeKey::Backend(bid)
            } else {
                let count = semantic_counts
                    .entry((cand.role.clone(), cand.label.clone()))
                    .or_insert(0);
                *count += 1;
                StableNodeKey::Semantic {
                    role: cand.role.clone(),
                    label: cand.label.clone(),
                    occurrence: *count,
                }
            }
        } else {
            let count = semantic_counts
                .entry((cand.role.clone(), cand.label.clone()))
                .or_insert(0);
            *count += 1;
            StableNodeKey::Semantic {
                role: cand.role.clone(),
                label: cand.label.clone(),
                occurrence: *count,
            }
        };
        out.push((key, cand));
    }

    out
}

fn build_full_snapshot(
    keyed: Vec<(StableNodeKey, CandidateNode)>,
) -> (
    Vec<SnapshotEntry>,
    HashMap<u32, usize>,
    u32,
    String,
    bool,
    Option<AxTreeDelta>,
) {
    let mut entries = Vec::with_capacity(keyed.len());
    let mut by_node_id = HashMap::with_capacity(keyed.len());
    let mut lines = Vec::with_capacity(keyed.len());
    let mut next_id: u32 = 1;

    for (key, cand) in keyed {
        let node_id = next_id;
        next_id += 1;
        let node = candidate_to_distilled(node_id, cand);
        lines.push(node.format_compact());
        by_node_id.insert(node_id, entries.len());
        entries.push(SnapshotEntry { key, node });
    }

    let max_id = next_id.saturating_sub(1);
    (entries, by_node_id, max_id, lines.join("\n"), false, None)
}

fn build_delta_snapshot(
    prev: &TargetSnapshot,
    keyed: Vec<(StableNodeKey, CandidateNode)>,
) -> (
    Vec<SnapshotEntry>,
    HashMap<u32, usize>,
    u32,
    String,
    bool,
    Option<AxTreeDelta>,
) {
    let prev_by_key: HashMap<&StableNodeKey, &DistilledNode> =
        prev.entries.iter().map(|e| (&e.key, &e.node)).collect();

    let mut entries = Vec::with_capacity(keyed.len());
    let mut by_node_id = HashMap::with_capacity(keyed.len());
    let mut matched_prev_keys: HashSet<StableNodeKey> = HashSet::new();

    let mut added = Vec::new();
    let mut modified = Vec::new();
    let mut diff_lines = Vec::new();
    let mut next_id = prev.max_node_id.saturating_add(1).max(1);

    for (key, cand) in keyed {
        if let Some(prev_node) = prev_by_key.get(&key) {
            matched_prev_keys.insert(key.clone());
            // Preserve the previous compact `node_id` so unchanged nodes stay addressable without re-emitting.
            let node = candidate_to_distilled(prev_node.node_id, cand);
            if node.semantic_differs_from(prev_node) {
                diff_lines.push(format!("~ {}", node.format_compact()));
                modified.push(node.clone());
            }
            by_node_id.insert(node.node_id, entries.len());
            entries.push(SnapshotEntry { key, node });
        } else {
            let node_id = next_id;
            next_id += 1;
            let node = candidate_to_distilled(node_id, cand);
            diff_lines.push(format!("+ {}", node.format_compact()));
            added.push(node.clone());
            by_node_id.insert(node.node_id, entries.len());
            entries.push(SnapshotEntry { key, node });
        }
    }

    let mut removed = Vec::new();
    for prev_entry in &prev.entries {
        if !matched_prev_keys.contains(&prev_entry.key) {
            diff_lines.push(format!("- {}", prev_entry.node.format_compact()));
            removed.push(prev_entry.node.clone());
        }
    }

    let content = if diff_lines.is_empty() {
        "(no changes)".to_string()
    } else {
        diff_lines.join("\n")
    };

    let max_id = next_id.saturating_sub(1).max(prev.max_node_id);
    let delta = AxTreeDelta {
        base_rev: prev.rev,
        added,
        modified,
        removed,
    };

    (entries, by_node_id, max_id, content, true, Some(delta))
}

fn candidate_to_distilled(node_id: u32, cand: CandidateNode) -> DistilledNode {
    DistilledNode {
        node_id,
        backend_node_id: cand.backend_node_id,
        role: cand.role,
        label: cand.label,
        value: cand.value,
        input_type: cand.input_type,
        http_method_hint: cand.http_method_hint,
        bounds: cand.bounds,
        is_interactive: cand.is_interactive,
        disabled: cand.disabled,
        checked: cand.checked,
        expanded: cand.expanded,
        url: cand.url,
    }
}

// ============================================================================
// CDP AXTree & DOM filtering rules
// ============================================================================

const INTERACTIVE_ROLES: &[&str] = &[
    "button",
    "link",
    "textbox",
    "searchbox",
    "combobox",
    "checkbox",
    "radio",
    "menuitem",
    "menuitemcheckbox",
    "menuitemradio",
    "tab",
    "option",
    "switch",
    "slider",
    "spinbutton",
    "listbox",
    "treeitem",
    "textarea",
    "select",
    "password",
    "date",
    "datetime",
    "time",
    "colorwell",
];

const LANDMARK_TEXT_ROLES: &[&str] = &["heading", "alert", "alertdialog", "dialog", "status"];

const IGNORED_CONTAINER_ROLES: &[&str] = &[
    "rootwebarea",
    "webarea",
    "generic",
    "genericcontainer",
    "none",
    "presentation",
    "inlinetextbox",
    "statictext",
    "linebreak",
    "layouttable",
    "layouttablerow",
    "layouttablecell",
    "paragraph",
    "section",
    "div",
    "span",
    "group",
    "list",
    "listitem",
    "listmarker",
    "image",
    "img",
    "canvas",
    "svgroot",
    "iframe",
    "region",
    "main",
    "navigation",
    "banner",
    "contentinfo",
    "complementary",
    "form",
];

fn normalize_role(raw: &str) -> String {
    let lower = raw.trim().to_ascii_lowercase();
    match lower.as_str() {
        "textfield" | "textinput" | "input" | "edittext" => "textbox".to_string(),
        "popupbutton" | "menulistpopup" | "dropdown" => "combobox".to_string(),
        "togglebutton" => "button".to_string(),
        "anchor" => "link".to_string(),
        _ => lower,
    }
}

fn is_interactive_role(role: &str) -> bool {
    INTERACTIVE_ROLES.contains(&role)
}

fn is_landmark_text_role(role: &str) -> bool {
    LANDMARK_TEXT_ROLES.contains(&role)
}

fn is_sensitive_input_type(input_type: Option<&str>) -> bool {
    let Some(t) = input_type else {
        return false;
    };
    let lower = t.to_ascii_lowercase();
    matches!(
        lower.as_str(),
        "password" | "cc-number" | "cc-csc" | "cc-exp" | "current-password" | "new-password"
    )
}

fn find_prop<'a>(props: &'a [CdpAxProperty], names: &[&str]) -> Option<&'a CdpAxValue> {
    props
        .iter()
        .find(|p| names.iter().any(|n| p.name.eq_ignore_ascii_case(n)))
        .map(|p| &p.value)
}

fn extract_cdp_candidates(
    tree: &CdpAxTree,
    viewport: ViewportRect,
    dom_hints: &HashMap<i64, SupplementalDomNode>,
) -> Vec<CandidateNode> {
    if tree.nodes.is_empty() {
        return Vec::new();
    }

    // Build parent lookup from both `parentId` and `childIds`.
    let mut node_by_id: HashMap<&str, &CdpAxNode> = HashMap::with_capacity(tree.nodes.len());
    let mut parent_map: HashMap<&str, &str> = HashMap::with_capacity(tree.nodes.len());

    for node in &tree.nodes {
        if !node.node_id.is_empty() {
            node_by_id.insert(node.node_id.as_str(), node);
        }
        if let Some(pid) = node.parent_id.as_deref() {
            if !node.node_id.is_empty() {
                parent_map.insert(node.node_id.as_str(), pid);
            }
        }
    }
    for node in &tree.nodes {
        if !node.node_id.is_empty() {
            for cid in &node.child_ids {
                parent_map
                    .entry(cid.as_str())
                    .or_insert(node.node_id.as_str());
            }
        }
    }

    // Check whether any node carries bounds (so headless synthetic trees with zero bounds aren't all dropped).
    let tree_has_any_bounds = tree.nodes.iter().any(|n| {
        n.bounds.is_some()
            || n.backend_dom_node_id
                .and_then(|bid| dom_hints.get(&bid))
                .and_then(|h| h.bounds)
                .is_some()
    });

    let mut out = Vec::new();

    for node in &tree.nodes {
        if node.ignored {
            continue;
        }

        let hint = node.backend_dom_node_id.and_then(|bid| dom_hints.get(&bid));

        // Filter nodes hidden directly or via any hidden ancestor.
        if is_cdp_node_hidden(node, hint)
            || has_hidden_ancestor(&node.node_id, &parent_map, &node_by_id, dom_hints)
        {
            continue;
        }

        let raw_role = node
            .role
            .as_ref()
            .and_then(CdpAxValue::as_str_value)
            .unwrap_or_default();
        let role = normalize_role(&raw_role);
        if role.is_empty() {
            continue;
        }

        // Determine bounds (direct -> supplemental DOM hint -> nearest ancestor with bounds).
        let bounds = node
            .bounds
            .or_else(|| hint.and_then(|h| h.bounds))
            .or_else(|| {
                nearest_ancestor_bounds(&node.node_id, &parent_map, &node_by_id, dom_hints)
            });

        // Viewport & non-zero area culling.
        if let Some(rect) = bounds {
            if !rect.is_non_empty() || !rect.intersects(&viewport) {
                continue;
            }
        } else if tree_has_any_bounds {
            // If bounds are available on the tree and this node still has none, skip invisible/detached nodes.
            continue;
        }

        let interactive = is_interactive_role(&role)
            || (!IGNORED_CONTAINER_ROLES.contains(&role.as_str())
                && is_explicitly_clickable_or_editable(node));
        let landmark_text = !interactive && is_landmark_text_role(&role);

        if !interactive && !landmark_text {
            continue;
        }

        let label = extract_cdp_label(node, &node_by_id);
        let value = node
            .value
            .as_ref()
            .and_then(CdpAxValue::as_str_value)
            .map(|v| v.trim().to_string())
            .filter(|v| !v.is_empty());

        // Landmarks/headings without text add zero semantic information.
        if landmark_text && label.is_empty() && value.is_none() {
            continue;
        }

        let input_type = extract_cdp_input_type(node, &role, hint);
        let http_method_hint =
            extract_cdp_http_method(node, hint, &parent_map, &node_by_id, dom_hints, interactive);

        let disabled = find_prop(&node.properties, &["disabled"])
            .and_then(CdpAxValue::as_bool_value)
            .unwrap_or(false);

        let checked = find_prop(&node.properties, &["checked"])
            .and_then(CdpAxValue::as_str_value)
            .filter(|v| !v.is_empty() && v != "false");

        let expanded =
            find_prop(&node.properties, &["expanded"]).and_then(CdpAxValue::as_bool_value);

        let url = find_prop(&node.properties, &["url", "href"])
            .and_then(CdpAxValue::as_str_value)
            .filter(|v| !v.is_empty());

        out.push(CandidateNode {
            backend_node_id: node.backend_dom_node_id,
            role,
            label,
            value,
            input_type,
            http_method_hint,
            bounds,
            is_interactive: interactive,
            disabled,
            checked,
            expanded,
            url,
        });
    }

    out
}

fn is_cdp_node_hidden(node: &CdpAxNode, hint: Option<&SupplementalDomNode>) -> bool {
    if hint.and_then(|h| h.hidden).unwrap_or(false) {
        return true;
    }
    if find_prop(&node.properties, &["hidden", "hiddenRoot", "aria-hidden"])
        .and_then(CdpAxValue::as_bool_value)
        .unwrap_or(false)
    {
        return true;
    }
    if find_prop(&node.properties, &["invisible"])
        .and_then(CdpAxValue::as_bool_value)
        .unwrap_or(false)
    {
        return true;
    }
    false
}

fn has_hidden_ancestor(
    node_id: &str,
    parent_map: &HashMap<&str, &str>,
    node_by_id: &HashMap<&str, &CdpAxNode>,
    dom_hints: &HashMap<i64, SupplementalDomNode>,
) -> bool {
    let mut cur = node_id;
    let mut hops = 0usize;
    while let Some(&pid) = parent_map.get(cur) {
        hops += 1;
        if hops > 64 {
            break;
        }
        if let Some(parent) = node_by_id.get(pid) {
            let hint = parent
                .backend_dom_node_id
                .and_then(|bid| dom_hints.get(&bid));
            if is_cdp_node_hidden(parent, hint) {
                return true;
            }
        }
        cur = pid;
    }
    false
}

fn nearest_ancestor_bounds(
    node_id: &str,
    parent_map: &HashMap<&str, &str>,
    node_by_id: &HashMap<&str, &CdpAxNode>,
    dom_hints: &HashMap<i64, SupplementalDomNode>,
) -> Option<ViewportRect> {
    let mut cur = node_id;
    let mut hops = 0usize;
    while let Some(&pid) = parent_map.get(cur) {
        hops += 1;
        if hops > 16 {
            break;
        }
        if let Some(parent) = node_by_id.get(pid) {
            // Do not inherit root document bounds (which would mask real off-screen nodes).
            let p_role = parent
                .role
                .as_ref()
                .and_then(CdpAxValue::as_str_value)
                .unwrap_or_default()
                .to_ascii_lowercase();
            if matches!(p_role.as_str(), "rootwebarea" | "webarea" | "document") {
                return None;
            }
            if let Some(b) = parent.bounds.or_else(|| {
                parent
                    .backend_dom_node_id
                    .and_then(|bid| dom_hints.get(&bid))
                    .and_then(|h| h.bounds)
            }) {
                return Some(b);
            }
        }
        cur = pid;
    }
    None
}

fn is_explicitly_clickable_or_editable(node: &CdpAxNode) -> bool {
    let clickable = find_prop(&node.properties, &["clickable"])
        .and_then(CdpAxValue::as_bool_value)
        .unwrap_or(false);
    let editable = find_prop(&node.properties, &["editable"])
        .and_then(CdpAxValue::as_str_value)
        .is_some_and(|v| !v.is_empty() && !v.eq_ignore_ascii_case("none"));
    clickable || editable
}

fn extract_cdp_label(node: &CdpAxNode, node_by_id: &HashMap<&str, &CdpAxNode>) -> String {
    let direct = node
        .name
        .as_ref()
        .and_then(CdpAxValue::as_str_value)
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            node.description
                .as_ref()
                .and_then(CdpAxValue::as_str_value)
                .filter(|s| !s.trim().is_empty())
        })
        .or_else(|| {
            find_prop(&node.properties, &["placeholder", "aria-label", "title"])
                .and_then(CdpAxValue::as_str_value)
                .filter(|s| !s.trim().is_empty())
        });

    if let Some(raw) = direct {
        return collapse_ws(&raw);
    }

    // Fallback: gather direct `StaticText` child names when the element itself has no computed name.
    let mut parts = Vec::new();
    for cid in &node.child_ids {
        if let Some(child) = node_by_id.get(cid.as_str()) {
            let child_role = child
                .role
                .as_ref()
                .and_then(CdpAxValue::as_str_value)
                .unwrap_or_default();
            if child_role.eq_ignore_ascii_case("StaticText") {
                if let Some(txt) = child.name.as_ref().and_then(CdpAxValue::as_str_value) {
                    let trimmed = txt.trim();
                    if !trimmed.is_empty() {
                        parts.push(trimmed.to_string());
                    }
                }
            }
        }
    }

    collapse_ws(&parts.join(" "))
}

fn extract_cdp_input_type(
    node: &CdpAxNode,
    normalized_role: &str,
    hint: Option<&SupplementalDomNode>,
) -> Option<String> {
    if let Some(t) = hint.and_then(|h| h.input_type.as_deref()) {
        if !t.trim().is_empty() {
            return Some(t.trim().to_ascii_lowercase());
        }
    }

    // Prioritize sensitive autocomplete hints (`cc-number`, `cc-csc`, `cc-exp`, `current-password`)
    // so `prism-guard` deterministically detects Red-tier credit card / password fields.
    if let Some(ac) = find_prop(&node.properties, &["autocomplete"])
        .and_then(CdpAxValue::as_str_value)
        .map(|s| s.trim().to_ascii_lowercase())
    {
        for token in ac.split_whitespace() {
            if matches!(token, "cc-number" | "cc-csc" | "cc-exp") {
                return Some(token.to_string());
            }
            if matches!(token, "current-password" | "new-password" | "password") {
                return Some("password".to_string());
            }
        }
    }

    if normalized_role == "password"
        || find_prop(&node.properties, &["protected", "isPassword"])
            .and_then(CdpAxValue::as_bool_value)
            .unwrap_or(false)
    {
        return Some("password".to_string());
    }

    find_prop(&node.properties, &["inputType", "input_type", "type"])
        .and_then(CdpAxValue::as_str_value)
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
}

fn extract_cdp_http_method(
    node: &CdpAxNode,
    hint: Option<&SupplementalDomNode>,
    parent_map: &HashMap<&str, &str>,
    node_by_id: &HashMap<&str, &CdpAxNode>,
    dom_hints: &HashMap<i64, SupplementalDomNode>,
    interactive: bool,
) -> Option<String> {
    if let Some(m) = hint.and_then(|h| h.http_method_hint.as_deref()) {
        let up = m.trim().to_ascii_uppercase();
        if !up.is_empty() {
            return Some(up);
        }
    }

    if let Some(m) = find_prop(
        &node.properties,
        &["httpMethod", "http_method", "formMethod", "method"],
    )
    .and_then(CdpAxValue::as_str_value)
    {
        let up = m.trim().to_ascii_uppercase();
        if !up.is_empty() {
            return Some(up);
        }
    }

    // Inherit enclosing `<form method="POST|PUT|DELETE|PATCH">` hint for interactive controls.
    if !interactive {
        return None;
    }

    let mut cur = node.node_id.as_str();
    let mut hops = 0usize;
    while let Some(&pid) = parent_map.get(cur) {
        hops += 1;
        if hops > 32 {
            break;
        }
        if let Some(parent) = node_by_id.get(pid) {
            if let Some(phint) = parent
                .backend_dom_node_id
                .and_then(|bid| dom_hints.get(&bid))
            {
                if let Some(m) = &phint.http_method_hint {
                    let up = m.trim().to_ascii_uppercase();
                    if !up.is_empty() {
                        return Some(up);
                    }
                }
            }
            if let Some(m) = find_prop(
                &parent.properties,
                &["httpMethod", "http_method", "formMethod", "method"],
            )
            .and_then(CdpAxValue::as_str_value)
            {
                let up = m.trim().to_ascii_uppercase();
                if !up.is_empty() {
                    return Some(up);
                }
            }
        }
        cur = pid;
    }

    None
}

fn extract_dom_candidates(nodes: &[DomNodeInput], viewport: ViewportRect) -> Vec<CandidateNode> {
    let any_bounds = nodes.iter().any(|n| n.bounds.is_some());
    let mut out = Vec::new();

    for n in nodes {
        if !n.visible {
            continue;
        }
        if let Some(rect) = n.bounds {
            if !rect.is_non_empty() || !rect.intersects(&viewport) {
                continue;
            }
        } else if any_bounds {
            continue;
        }

        let role = n
            .role
            .as_deref()
            .filter(|r| !r.trim().is_empty())
            .map(normalize_role)
            .unwrap_or_else(|| infer_role_from_dom_tag(&n.tag, n.input_type.as_deref()));

        let interactive = is_interactive_role(&role);
        let landmark = !interactive && is_landmark_text_role(&role);
        if !interactive && !landmark {
            continue;
        }

        let label = collapse_ws(&n.label);
        if landmark && label.is_empty() {
            continue;
        }

        let input_type = n
            .autocomplete
            .as_deref()
            .and_then(|ac| {
                ac.split_whitespace().find_map(|tok| {
                    let t = tok.to_ascii_lowercase();
                    if matches!(t.as_str(), "cc-number" | "cc-csc" | "cc-exp") {
                        Some(t)
                    } else if matches!(t.as_str(), "current-password" | "new-password") {
                        Some("password".to_string())
                    } else {
                        None
                    }
                })
            })
            .or_else(|| {
                n.input_type
                    .as_deref()
                    .map(|s| s.trim().to_ascii_lowercase())
                    .filter(|s| !s.is_empty())
            });

        let http_method_hint = n
            .http_method_hint
            .as_deref()
            .map(|s| s.trim().to_ascii_uppercase())
            .filter(|s| !s.is_empty());

        out.push(CandidateNode {
            backend_node_id: n.backend_node_id,
            role,
            label,
            value: n
                .value
                .as_deref()
                .map(str::trim)
                .filter(|v| !v.is_empty())
                .map(str::to_string),
            input_type,
            http_method_hint,
            bounds: n.bounds,
            is_interactive: interactive,
            disabled: n.disabled,
            checked: n.checked.clone().filter(|c| !c.is_empty() && c != "false"),
            expanded: n.expanded,
            url: n.url.clone().filter(|u| !u.is_empty()),
        });
    }

    out
}

fn infer_role_from_dom_tag(tag: &str, input_type: Option<&str>) -> String {
    match tag.trim().to_ascii_lowercase().as_str() {
        "button" => "button".to_string(),
        "a" => "link".to_string(),
        "textarea" => "textbox".to_string(),
        "select" => "combobox".to_string(),
        "option" => "option".to_string(),
        "h1" | "h2" | "h3" | "h4" | "h5" | "h6" => "heading".to_string(),
        "input" => match input_type
            .unwrap_or("text")
            .trim()
            .to_ascii_lowercase()
            .as_str()
        {
            "submit" | "button" | "reset" => "button".to_string(),
            "checkbox" => "checkbox".to_string(),
            "radio" => "radio".to_string(),
            "search" => "searchbox".to_string(),
            "range" => "slider".to_string(),
            "number" => "spinbutton".to_string(),
            "hidden" => "none".to_string(),
            _ => "textbox".to_string(),
        },
        other => normalize_role(other),
    }
}

fn collapse_ws(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut prev_ws = true;
    for ch in s.chars() {
        if ch.is_whitespace() {
            if !prev_ws {
                out.push(' ');
                prev_ws = true;
            }
        } else {
            out.push(ch);
            prev_ws = false;
        }
    }
    if out.ends_with(' ') {
        out.pop();
    }
    out
}

fn push_escaped_inline(out: &mut String, text: &str, max_chars: usize) {
    let mut truncated = false;
    for (count, ch) in text.chars().enumerate() {
        if count >= max_chars {
            truncated = true;
            break;
        }
        match ch {
            '"' => out.push_str("\\\""),
            '\n' | '\r' | '\t' => out.push(' '),
            _ => out.push(ch),
        }
    }
    if truncated {
        out.push('…');
    }
}
