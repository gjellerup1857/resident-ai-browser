//! Real-time DOM mutation subscription hub (`prism_subscribe_dom` / `prism_unsubscribe_dom`)
//! supporting authenticated SSE (`GET /mcp/events`) and `stdio` JSON-RPC 2.0 notifications.

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::RwLock;
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tokio::sync::broadcast;

use crate::error::McpBackendError;

/// Maximum number of concurrent DOM subscriptions permitted per server instance.
pub const MAX_ACTIVE_DOM_SUBSCRIPTIONS: usize = 128;
/// Bounded broadcast channel capacity for pending DOM change notifications.
pub const DOM_EVENT_CHANNEL_CAPACITY: usize = 256;
/// Maximum UTF-8 byte length kept for each event text snippet to prevent unbounded memory use.
pub const MAX_DOM_SNIPPET_BYTES: usize = 2048;
/// Minimum allowed debounce interval in milliseconds.
pub const MIN_DOM_DEBOUNCE_MS: u32 = 50;
/// Maximum allowed debounce interval in milliseconds.
pub const MAX_DOM_DEBOUNCE_MS: u32 = 10_000;
/// Default debounce interval in milliseconds.
pub const DEFAULT_DOM_DEBOUNCE_MS: u32 = 250;

/// Standard MCP JSON-RPC notification method emitted when a subscribed DOM selector changes.
pub const DOM_CHANGED_NOTIFICATION_METHOD: &str = "notifications/prism/dom_changed";

/// Kind of DOM mutation observed on a subscribed target element.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DomChangeKind {
    Added,
    Removed,
    TextChanged,
    AttributeChanged,
    Matched,
}

/// Active DOM subscription descriptor tracked by [`DomSubscriptionHub`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DomSubscriptionSpec {
    pub subscription_id: String,
    pub target_id: String,
    pub selector: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text_contains: Option<String>,
    pub debounce_ms: u32,
    pub created_at_epoch_ms: u64,
}

/// Structured DOM change payload broadcast to subscribed MCP clients.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DomChangeEvent {
    pub subscription_id: String,
    pub target_id: String,
    pub selector: String,
    pub url: String,
    pub change_type: DomChangeKind,
    pub snippet: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub matched_text: Option<String>,
    pub observed_at_epoch_ms: u64,
}

/// Thread-safe hub managing active DOM subscriptions and broadcasting JSON-RPC notifications.
#[derive(Debug)]
pub struct DomSubscriptionHub {
    subscriptions: RwLock<HashMap<String, DomSubscriptionSpec>>,
    sender: broadcast::Sender<DomChangeEvent>,
    next_id: AtomicU64,
}

impl Default for DomSubscriptionHub {
    fn default() -> Self {
        Self::new()
    }
}

impl DomSubscriptionHub {
    /// Creates a new empty [`DomSubscriptionHub`] backed by a bounded Tokio broadcast channel.
    pub fn new() -> Self {
        let (sender, _) = broadcast::channel(DOM_EVENT_CHANNEL_CAPACITY);
        Self {
            subscriptions: RwLock::new(HashMap::new()),
            sender,
            next_id: AtomicU64::new(1),
        }
    }

    /// Registers a new DOM subscription and returns its assigned [`DomSubscriptionSpec`].
    pub fn subscribe(
        &self,
        target_id: String,
        selector: String,
        text_contains: Option<String>,
        debounce_ms: u32,
    ) -> Result<DomSubscriptionSpec, McpBackendError> {
        let mut guard = self
            .subscriptions
            .write()
            .map_err(|_| McpBackendError::Internal("DOM subscription lock poisoned".to_owned()))?;

        if guard.len() >= MAX_ACTIVE_DOM_SUBSCRIPTIONS {
            return Err(McpBackendError::StepBudgetExceeded(format!(
                "active DOM subscription limit ({MAX_ACTIVE_DOM_SUBSCRIPTIONS}) reached"
            )));
        }

        let seq = self.next_id.fetch_add(1, Ordering::Relaxed);
        let subscription_id = format!("domsub-{seq}");
        let spec = DomSubscriptionSpec {
            subscription_id: subscription_id.clone(),
            target_id,
            selector,
            text_contains,
            debounce_ms: debounce_ms.clamp(MIN_DOM_DEBOUNCE_MS, MAX_DOM_DEBOUNCE_MS),
            created_at_epoch_ms: now_epoch_ms(),
        };
        guard.insert(subscription_id, spec.clone());
        Ok(spec)
    }

    /// Registers an externally generated subscription spec (e.g. returned by a live Session Bridge).
    pub fn register_external_subscription(
        &self,
        spec: DomSubscriptionSpec,
    ) -> Result<DomSubscriptionSpec, McpBackendError> {
        let mut guard = self
            .subscriptions
            .write()
            .map_err(|_| McpBackendError::Internal("DOM subscription lock poisoned".to_owned()))?;

        if !guard.contains_key(&spec.subscription_id) && guard.len() >= MAX_ACTIVE_DOM_SUBSCRIPTIONS
        {
            return Err(McpBackendError::StepBudgetExceeded(format!(
                "active DOM subscription limit ({MAX_ACTIVE_DOM_SUBSCRIPTIONS}) reached"
            )));
        }

        guard.insert(spec.subscription_id.clone(), spec.clone());
        Ok(spec)
    }

    /// Removes an active subscription by ID, returning `true` if it existed.
    pub fn unsubscribe(&self, subscription_id: &str) -> bool {
        self.subscriptions
            .write()
            .map(|mut guard| guard.remove(subscription_id).is_some())
            .unwrap_or(false)
    }

    /// Revokes all active DOM subscriptions bound to `target_id` (e.g. when a tab navigates
    /// into a Zero-AI sensitive domain or closes), returning the number of revoked subscriptions.
    pub fn unsubscribe_target(&self, target_id: &str) -> usize {
        self.subscriptions
            .write()
            .map(|mut guard| {
                let before = guard.len();
                guard.retain(|_, spec| spec.target_id != target_id);
                before.saturating_sub(guard.len())
            })
            .unwrap_or(0)
    }

    /// Returns a snapshot of all currently active DOM subscriptions.
    pub fn list_subscriptions(&self) -> Vec<DomSubscriptionSpec> {
        self.subscriptions
            .read()
            .map(|guard| {
                let mut items: Vec<DomSubscriptionSpec> = guard.values().cloned().collect();
                items.sort_by(|a, b| a.subscription_id.cmp(&b.subscription_id));
                items
            })
            .unwrap_or_default()
    }

    /// Looks up a single active subscription by ID.
    pub fn get_subscription(&self, subscription_id: &str) -> Option<DomSubscriptionSpec> {
        self.subscriptions
            .read()
            .ok()
            .and_then(|guard| guard.get(subscription_id).cloned())
    }

    /// Subscribes a transport receiver (SSE stream or stdio push loop) to broadcast DOM events.
    pub fn subscribe_receiver(&self) -> broadcast::Receiver<DomChangeEvent> {
        self.sender.subscribe()
    }

    /// Publishes a DOM mutation event if the referenced subscription is still active and passes
    /// its optional `text_contains` filter. Returns the number of notified receivers.
    pub fn publish_change(&self, mut event: DomChangeEvent) -> usize {
        let spec = match self.get_subscription(&event.subscription_id) {
            Some(spec) => spec,
            None => return 0,
        };

        if event.target_id != spec.target_id {
            return 0;
        }

        // Redact credentials from URL, snippet, and matched_text BEFORE filtering or delivery
        // so `text_contains` can never act as an oracle over sensitive tokens.
        event.url = crate::extensions::redact_sensitive_url(&event.url);
        event.snippet = crate::extensions::redact_inline_credentials(&event.snippet);
        if let Some(ref matched) = event.matched_text {
            event.matched_text = Some(crate::extensions::redact_inline_credentials(matched));
        }

        if let Some(ref needle) = spec.text_contains {
            let hay_snippet = event.snippet.to_ascii_lowercase();
            let hay_matched = event
                .matched_text
                .as_deref()
                .unwrap_or("")
                .to_ascii_lowercase();
            let needle_lower = needle.to_ascii_lowercase();
            if !hay_snippet.contains(&needle_lower) && !hay_matched.contains(&needle_lower) {
                return 0;
            }
        }

        event.snippet = truncate_utf8(&event.snippet, MAX_DOM_SNIPPET_BYTES);
        if let Some(ref matched) = event.matched_text {
            event.matched_text = Some(truncate_utf8(matched, MAX_DOM_SNIPPET_BYTES));
        }
        if event.observed_at_epoch_ms == 0 {
            event.observed_at_epoch_ms = now_epoch_ms();
        }

        self.sender.send(event).unwrap_or(0)
    }

    /// Formats a [`DomChangeEvent`] as a standard JSON-RPC 2.0 notification object.
    pub fn format_jsonrpc_notification(event: &DomChangeEvent) -> Value {
        json!({
            "jsonrpc": "2.0",
            "method": DOM_CHANGED_NOTIFICATION_METHOD,
            "params": event,
        })
    }

    /// Formats a [`DomChangeEvent`] as a single Server-Sent Events (SSE) message frame.
    pub fn format_sse_frame(event: &DomChangeEvent) -> String {
        let payload = Self::format_jsonrpc_notification(event);
        let serialized = serde_json::to_string(&payload).unwrap_or_else(|_| "{}".to_owned());
        format!("event: message\ndata: {serialized}\n\n")
    }
}

pub(crate) fn now_epoch_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn truncate_utf8(input: &str, max_bytes: usize) -> String {
    if input.len() <= max_bytes {
        return input.to_owned();
    }
    let mut end = max_bytes;
    while end > 0 && !input.is_char_boundary(end) {
        end -= 1;
    }
    input[..end].to_owned()
}
