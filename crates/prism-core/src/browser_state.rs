//! In-memory browser target state for main tabs and the native macOS Side Panel Rail.
//!
//! Tracks active tab resolution (`@active_tab`, `@sidepanel`, or explicit `target_id`),
//! raw HTML / CDP AXTree payloads for distillation, and physical teardown of Side Panel
//! state on `SidePanelCommand::Close`.

use std::collections::HashMap;

use serde::{Deserialize, Serialize};

use crate::types::{PrismError, SidePanelCommand, SidePanelResult, TargetKind};

pub const ACTIVE_TAB_ALIAS: &str = "@active_tab";
pub const SIDEPANEL_TARGET_ID: &str = "@sidepanel";

/// Interactive element metadata associated with a distilled AXTree node.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct InteractiveNodeMeta {
    pub node_id: u32,
    pub backend_node_id: Option<i64>,
    pub role: String,
    pub label: String,
    pub value: Option<String>,
    pub input_type: Option<String>,
    pub http_method_hint: Option<String>,
}

/// Live content & state of a single browser target (main tab or side panel).
#[derive(Debug, Clone)]
pub struct TargetState {
    pub target_id: String,
    pub kind: TargetKind,
    pub url: String,
    pub title: String,
    pub is_active: bool,
    pub ai_read_enabled: bool,
    pub html: String,
    pub raw_axtree_json: Option<String>,
    pub axtree_rev: u64,
    /// Maps strictly monotonic external `axtree_rev` values to `AxTreeDistiller` internal snapshot revs.
    pub ext_to_distiller_rev: HashMap<u64, u64>,
    pub nodes: HashMap<u32, InteractiveNodeMeta>,
    pub is_hibernated: bool,
}

impl TargetState {
    pub fn new_main_tab(
        target_id: impl Into<String>,
        url: impl Into<String>,
        title: impl Into<String>,
    ) -> Self {
        Self {
            target_id: target_id.into(),
            kind: TargetKind::MainTab,
            url: url.into(),
            title: title.into(),
            is_active: false,
            ai_read_enabled: true,
            html: String::new(),
            raw_axtree_json: None,
            axtree_rev: 1,
            ext_to_distiller_rev: HashMap::new(),
            nodes: HashMap::new(),
            is_hibernated: false,
        }
    }

    pub fn new_sidepanel(url: impl Into<String>, ai_read_enabled: bool) -> Self {
        Self {
            target_id: SIDEPANEL_TARGET_ID.to_string(),
            kind: TargetKind::SidePanel,
            url: url.into(),
            title: "Side Panel".to_string(),
            is_active: false,
            ai_read_enabled,
            html: String::new(),
            raw_axtree_json: None,
            axtree_rev: 1,
            ext_to_distiller_rev: HashMap::new(),
            nodes: HashMap::new(),
            is_hibernated: false,
        }
    }

    /// Increment `axtree_rev` whenever page DOM/navigation mutates.
    pub fn bump_revision(&mut self) -> u64 {
        self.axtree_rev = self.axtree_rev.saturating_add(1).max(1);
        self.axtree_rev
    }
}

/// Manages open main tabs and the optional, independently allocated Side Panel `WebContents`.
#[derive(Debug, Default)]
pub struct BrowserState {
    tabs: Vec<TargetState>,
    active_tab_id: Option<String>,
    /// `None` when Side Panel is closed (physically torn down, zero RAM retained).
    sidepanel: Option<TargetState>,
    /// Preserved user preference for Side Panel AI Read permission across open/close.
    sidepanel_ai_read_pref: bool,
}

impl BrowserState {
    pub fn new() -> Self {
        Self {
            tabs: Vec::new(),
            active_tab_id: None,
            sidepanel: None,
            sidepanel_ai_read_pref: true,
        }
    }

    /// Insert or update a main browser tab.
    pub fn upsert_main_tab(
        &mut self,
        target_id: impl Into<String>,
        url: impl Into<String>,
        title: impl Into<String>,
        make_active: bool,
    ) {
        let target_id = target_id.into();
        let url = url.into();
        let title = title.into();

        if let Some(existing) = self.tabs.iter_mut().find(|t| t.target_id == target_id) {
            if existing.url != url {
                existing.bump_revision();
                existing.nodes.clear();
                existing.ext_to_distiller_rev.clear();
            }
            existing.url = url;
            existing.title = title;
            existing.is_hibernated = false;
        } else {
            self.tabs
                .push(TargetState::new_main_tab(target_id.clone(), url, title));
        }

        if make_active || self.active_tab_id.is_none() {
            self.set_active_tab(&target_id);
        }
    }

    pub fn set_active_tab(&mut self, target_id: &str) -> bool {
        let found = self.tabs.iter().any(|t| t.target_id == target_id);
        if !found {
            return false;
        }
        self.active_tab_id = Some(target_id.to_string());
        for tab in &mut self.tabs {
            tab.is_active = tab.target_id == target_id;
        }
        true
    }

    pub fn remove_tab(&mut self, target_id: &str) -> bool {
        let before = self.tabs.len();
        self.tabs.retain(|t| t.target_id != target_id);
        if self.tabs.len() == before {
            return false;
        }
        if self.active_tab_id.as_deref() == Some(target_id) {
            let next_id = self.tabs.first().map(|t| t.target_id.clone());
            self.active_tab_id = next_id.clone();
            for tab in &mut self.tabs {
                tab.is_active = Some(tab.target_id.as_str()) == next_id.as_deref();
            }
        }
        true
    }

    /// Attach latest HTML / CDP AXTree snapshot to a target (main tab or `@sidepanel`).
    pub fn update_target_content(
        &mut self,
        target_id: &str,
        html: Option<String>,
        raw_axtree_json: Option<String>,
        nodes: Option<Vec<InteractiveNodeMeta>>,
    ) -> Result<u64, PrismError> {
        let target = self.resolve_mut(target_id)?;
        if let Some(h) = html {
            target.html = h;
        }
        if let Some(ax) = raw_axtree_json {
            target.raw_axtree_json = Some(ax);
        }
        if let Some(node_list) = nodes {
            target.nodes = node_list.into_iter().map(|n| (n.node_id, n)).collect();
        }
        target.is_hibernated = false;
        Ok(target.bump_revision())
    }

    /// Release heavy in-memory page buffers for a hibernated main tab.
    pub fn mark_tab_hibernated(&mut self, target_id: &str) -> Result<(), PrismError> {
        let target = self
            .tabs
            .iter_mut()
            .find(|t| t.target_id == target_id)
            .ok_or(PrismError::TargetNotFound)?;
        target.html.clear();
        target.html.shrink_to_fit();
        target.raw_axtree_json = None;
        target.ext_to_distiller_rev.clear();
        target.nodes.clear();
        target.nodes.shrink_to_fit();
        target.is_hibernated = true;
        Ok(())
    }

    /// Control native Side Panel Rail (`Open` / `Close` physical teardown / `Navigate` / `ToggleAiRead`).
    pub fn control_sidepanel(
        &mut self,
        command: SidePanelCommand,
        url: Option<String>,
        ai_read_enabled: Option<bool>,
    ) -> Result<SidePanelResult, PrismError> {
        match command {
            SidePanelCommand::Open => {
                if self.sidepanel.is_none() {
                    let initial_url = url.unwrap_or_else(|| "about:blank".to_string());
                    self.sidepanel = Some(TargetState::new_sidepanel(
                        initial_url,
                        self.sidepanel_ai_read_pref,
                    ));
                } else if let (Some(sp), Some(new_url)) = (self.sidepanel.as_mut(), url) {
                    if sp.url != new_url {
                        sp.url = new_url;
                        sp.html.clear();
                        sp.raw_axtree_json = None;
                        sp.ext_to_distiller_rev.clear();
                        sp.nodes.clear();
                        sp.bump_revision();
                    }
                }
            }
            SidePanelCommand::Close => {
                // Physical teardown: drop entire SidePanel TargetState to free all content/DOM memory.
                self.sidepanel = None;
            }
            SidePanelCommand::Navigate => {
                let target_url = url.ok_or(PrismError::InternalError)?;
                match self.sidepanel.as_mut() {
                    Some(sp) => {
                        sp.url = target_url;
                        sp.html.clear();
                        sp.raw_axtree_json = None;
                        sp.ext_to_distiller_rev.clear();
                        sp.nodes.clear();
                        sp.bump_revision();
                    }
                    None => {
                        self.sidepanel = Some(TargetState::new_sidepanel(
                            target_url,
                            self.sidepanel_ai_read_pref,
                        ));
                    }
                }
            }
            SidePanelCommand::ToggleAiRead => {
                let enabled = ai_read_enabled.unwrap_or(!self.sidepanel_ai_read_pref);
                self.sidepanel_ai_read_pref = enabled;
                if let Some(sp) = self.sidepanel.as_mut() {
                    sp.ai_read_enabled = enabled;
                }
            }
        }

        Ok(self.sidepanel_status())
    }

    pub fn sidepanel_status(&self) -> SidePanelResult {
        match &self.sidepanel {
            Some(sp) => SidePanelResult {
                is_open: true,
                current_url: Some(sp.url.clone()),
                ai_read_enabled: sp.ai_read_enabled,
            },
            None => SidePanelResult {
                is_open: false,
                current_url: None,
                ai_read_enabled: self.sidepanel_ai_read_pref,
            },
        }
    }

    pub fn all_targets(&self) -> Vec<&TargetState> {
        let mut list: Vec<&TargetState> = self.tabs.iter().collect();
        if let Some(sp) = &self.sidepanel {
            list.push(sp);
        }
        list
    }

    pub fn resolve(&self, target_id: &str) -> Result<&TargetState, PrismError> {
        if target_id == SIDEPANEL_TARGET_ID {
            return self.sidepanel.as_ref().ok_or(PrismError::TargetNotFound);
        }
        if target_id == ACTIVE_TAB_ALIAS {
            let active_id = self
                .active_tab_id
                .as_deref()
                .ok_or(PrismError::TargetNotFound)?;
            return self
                .tabs
                .iter()
                .find(|t| t.target_id == active_id)
                .ok_or(PrismError::TargetNotFound);
        }
        self.tabs
            .iter()
            .find(|t| t.target_id == target_id)
            .ok_or(PrismError::TargetNotFound)
    }

    pub fn resolve_mut(&mut self, target_id: &str) -> Result<&mut TargetState, PrismError> {
        if target_id == SIDEPANEL_TARGET_ID {
            return self.sidepanel.as_mut().ok_or(PrismError::TargetNotFound);
        }
        if target_id == ACTIVE_TAB_ALIAS {
            let active_id = self
                .active_tab_id
                .clone()
                .ok_or(PrismError::TargetNotFound)?;
            return self
                .tabs
                .iter_mut()
                .find(|t| t.target_id == active_id)
                .ok_or(PrismError::TargetNotFound);
        }
        self.tabs
            .iter_mut()
            .find(|t| t.target_id == target_id)
            .ok_or(PrismError::TargetNotFound)
    }
}
