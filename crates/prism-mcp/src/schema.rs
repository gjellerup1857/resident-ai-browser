//! Contract-driven MCP tool catalog and strict JSON Schema argument validation.
//!
//! The canonical tool schemas are loaded directly from `contracts/mcp/prism-mcp.schema.json` at
//! compile time so `tools/list` never drifts from the single source of truth.

use std::sync::OnceLock;

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use url::Url;

use crate::types::{
    ActInput, ActionKind, ReadMode, ReadPageInput, RunDslInput, ShieldMode, ShieldsControlInput,
    SidePanelAction, SidePanelControlInput,
};

/// Embedded Single Source of Truth contract JSON.
pub const CONTRACT_SCHEMA_JSON: &str = include_str!("../../../contracts/mcp/prism-mcp.schema.json");

/// Exact allowlist of the 6 tools permitted to be exposed over MCP.
///
/// Security invariant: No security policy mutation tool (e.g. `update_security_policy`) may ever
/// appear here.
pub const ALLOWED_TOOL_NAMES: [&str; 6] = [
    "prism_list_targets",
    "prism_read_page",
    "prism_act",
    "prism_sidepanel_control",
    "prism_shields_control",
    "prism_run_dsl",
];

/// Default `max_tokens` for `prism_read_page`.
pub const DEFAULT_READ_MAX_TOKENS: u32 = 2048;
/// Minimum allowed `max_tokens` for `prism_read_page`.
pub const MIN_READ_MAX_TOKENS: u32 = 256;
/// Maximum allowed `max_tokens` for `prism_read_page`.
pub const MAX_READ_MAX_TOKENS: u32 = 8192;

/// Default `max_steps` for `prism_run_dsl`.
pub const DEFAULT_DSL_MAX_STEPS: u8 = 10;
/// Minimum allowed `max_steps` for `prism_run_dsl`.
pub const MIN_DSL_MAX_STEPS: u8 = 1;
/// Hard maximum allowed `max_steps` for `prism_run_dsl` via MCP.
pub const MAX_DSL_MAX_STEPS: u8 = 15;

/// MCP `tools/list` tool descriptor aligned with MCP protocol + contract schema.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McpToolDefinition {
    pub name: String,
    pub description: String,
    pub input_schema: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub output_schema: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub annotations: Option<Value>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ContractFile {
    tools: Vec<ContractTool>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ContractTool {
    name: String,
    risk_tier: String,
    description: String,
    input_schema: Value,
    #[serde(default)]
    output_schema: Option<Value>,
}

/// Parsed and validated invocation targeting one of the 6 allowed MCP tools.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ValidatedToolCall {
    ListTargets,
    ReadPage(ReadPageInput),
    Act(ActInput),
    SidePanelControl(SidePanelControlInput),
    ShieldsControl(ShieldsControlInput),
    RunDsl(RunDslInput),
}

/// Validation failure surfaced as JSON-RPC `-32602` (`Invalid params`).
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("{0}")]
pub struct ValidationError(pub String);

static TOOL_CATALOG: OnceLock<Vec<McpToolDefinition>> = OnceLock::new();

/// Returns the immutable list of exactly 6 MCP tool definitions derived from the contract JSON.
pub fn tool_definitions() -> &'static [McpToolDefinition] {
    TOOL_CATALOG.get_or_init(|| {
        let contract: ContractFile = serde_json::from_str(CONTRACT_SCHEMA_JSON)
            .expect("contracts/mcp/prism-mcp.schema.json must be valid JSON");

        assert_eq!(
            contract.tools.len(),
            ALLOWED_TOOL_NAMES.len(),
            "contract must define exactly 6 MCP tools"
        );

        let mut defs = Vec::with_capacity(ALLOWED_TOOL_NAMES.len());
        for (idx, tool) in contract.tools.into_iter().enumerate() {
            assert_eq!(
                tool.name, ALLOWED_TOOL_NAMES[idx],
                "contract tool at index {idx} drifted from allowlist"
            );
            assert!(
                !is_forbidden_security_tool_name(&tool.name),
                "security invariant violated: forbidden tool '{}' in contract",
                tool.name
            );

            let annotations = core_tool_annotations(&tool.name, &tool.risk_tier);
            defs.push(McpToolDefinition {
                name: tool.name,
                description: tool.description,
                input_schema: tool.input_schema,
                output_schema: tool.output_schema,
                annotations: Some(annotations),
            });
        }
        defs
    })
}

/// Builds MCP 2026 standard tool annotations (`readOnlyHint`, `destructiveHint`, `idempotentHint`,
/// `openWorldHint`) alongside the contract `riskTier` metadata without modifying read-only
/// `contracts/mcp/prism-mcp.schema.json`.
fn core_tool_annotations(tool_name: &str, risk_tier: &str) -> Value {
    let (read_only, destructive, idempotent, open_world) = match tool_name {
        "prism_list_targets" => (true, false, true, false),
        "prism_read_page" => (true, false, true, true),
        "prism_act" => (false, false, false, true),
        "prism_sidepanel_control" => (false, false, false, true),
        "prism_shields_control" => (false, false, true, false),
        "prism_run_dsl" => (false, true, false, true),
        _ => (false, true, false, true),
    };

    serde_json::json!({
        "riskTier": risk_tier,
        "readOnlyHint": read_only,
        "destructiveHint": destructive,
        "idempotentHint": idempotent,
        "openWorldHint": open_world
    })
}

/// Guard helper asserting no security-policy mutation tool name can ever slip through.
pub fn is_forbidden_security_tool_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    lower.contains("security_policy")
        || lower.contains("update_policy")
        || lower.contains("expert_mode")
        || lower.contains("relax_guard")
        || lower.contains("disable_zero_ai")
        || lower.contains("bypass_guard")
}

/// Validates a `tools/call` invocation (`name` + `arguments`) strictly against the contract schema.
///
/// Enforces:
/// - Only the 6 allowlisted tools may be called.
/// - `additionalProperties: false` on every tool (unknown fields return `ValidationError`).
/// - All type, enum, range, default, and conditional required rules.
pub fn validate_tool_call(
    name: &str,
    arguments: Option<&Value>,
) -> Result<ValidatedToolCall, ValidationError> {
    if is_forbidden_security_tool_name(name) {
        return Err(ValidationError(format!(
            "tool '{name}' is prohibited: security policy mutation is never exposed via MCP"
        )));
    }

    let obj = extract_arguments_object(arguments)?;

    match name {
        "prism_list_targets" => {
            reject_unknown_fields(obj, &[])?;
            Ok(ValidatedToolCall::ListTargets)
        }
        "prism_read_page" => Ok(ValidatedToolCall::ReadPage(parse_read_page(obj)?)),
        "prism_act" => Ok(ValidatedToolCall::Act(parse_act(obj)?)),
        "prism_sidepanel_control" => Ok(ValidatedToolCall::SidePanelControl(
            parse_sidepanel_control(obj)?,
        )),
        "prism_shields_control" => Ok(ValidatedToolCall::ShieldsControl(parse_shields_control(
            obj,
        )?)),
        "prism_run_dsl" => Ok(ValidatedToolCall::RunDsl(parse_run_dsl(obj)?)),
        other => Err(ValidationError(format!("unknown tool '{other}'"))),
    }
}

fn extract_arguments_object(
    arguments: Option<&Value>,
) -> Result<&Map<String, Value>, ValidationError> {
    static EMPTY: OnceLock<Map<String, Value>> = OnceLock::new();
    match arguments {
        None => Ok(EMPTY.get_or_init(Map::new)),
        Some(Value::Object(map)) => Ok(map),
        Some(_) => Err(ValidationError(
            "tool 'arguments' must be a JSON object".to_owned(),
        )),
    }
}

fn reject_unknown_fields(
    obj: &Map<String, Value>,
    allowed: &[&str],
) -> Result<(), ValidationError> {
    for key in obj.keys() {
        if !allowed.contains(&key.as_str()) {
            return Err(ValidationError(format!(
                "unknown parameter '{key}' (additionalProperties: false)"
            )));
        }
    }
    Ok(())
}

fn require_non_empty_string(
    obj: &Map<String, Value>,
    field: &str,
) -> Result<String, ValidationError> {
    let value = obj
        .get(field)
        .ok_or_else(|| ValidationError(format!("missing required parameter '{field}'")))?;
    let s = value
        .as_str()
        .ok_or_else(|| ValidationError(format!("parameter '{field}' must be a string")))?;
    if s.trim().is_empty() {
        return Err(ValidationError(format!(
            "parameter '{field}' must not be empty"
        )));
    }
    Ok(s.to_owned())
}

fn optional_string(
    obj: &Map<String, Value>,
    field: &str,
) -> Result<Option<String>, ValidationError> {
    match obj.get(field) {
        None => Ok(None),
        Some(v) => v
            .as_str()
            .map(|s| Some(s.to_owned()))
            .ok_or_else(|| ValidationError(format!("parameter '{field}' must be a string"))),
    }
}

fn parse_exact_integer(value: &Value, field: &str) -> Result<i128, ValidationError> {
    if let Some(n) = value.as_i64() {
        return Ok(i128::from(n));
    }
    if let Some(n) = value.as_u64() {
        return Ok(i128::from(n));
    }
    Err(ValidationError(format!(
        "parameter '{field}' must be an integer"
    )))
}

fn parse_read_page(obj: &Map<String, Value>) -> Result<ReadPageInput, ValidationError> {
    reject_unknown_fields(obj, &["target_id", "mode", "delta_since_rev", "max_tokens"])?;

    let target_id = require_non_empty_string(obj, "target_id")?;

    let mode = match obj.get("mode") {
        None => ReadMode::AxTree,
        Some(v) => match v.as_str() {
            Some("reader") => ReadMode::Reader,
            Some("axtree") => ReadMode::AxTree,
            _ => {
                return Err(ValidationError(
                    "parameter 'mode' must be one of: \"reader\", \"axtree\"".to_owned(),
                ))
            }
        },
    };

    let delta_since_rev = match obj.get("delta_since_rev") {
        None => None,
        Some(v) => {
            let n = parse_exact_integer(v, "delta_since_rev")?;
            if n < 0 || n > i128::from(u64::MAX) {
                return Err(ValidationError(
                    "parameter 'delta_since_rev' must be an integer >= 0".to_owned(),
                ));
            }
            Some(n as u64)
        }
    };

    let max_tokens = match obj.get("max_tokens") {
        None => DEFAULT_READ_MAX_TOKENS,
        Some(v) => {
            let n = parse_exact_integer(v, "max_tokens")?;
            if n < i128::from(MIN_READ_MAX_TOKENS) || n > i128::from(MAX_READ_MAX_TOKENS) {
                return Err(ValidationError(format!(
                    "parameter 'max_tokens' must be between {MIN_READ_MAX_TOKENS} and {MAX_READ_MAX_TOKENS}, got {n}"
                )));
            }
            n as u32
        }
    };

    Ok(ReadPageInput {
        target_id,
        mode,
        delta_since_rev,
        max_tokens,
    })
}

fn parse_act(obj: &Map<String, Value>) -> Result<ActInput, ValidationError> {
    reject_unknown_fields(
        obj,
        &[
            "target_id",
            "axtree_rev",
            "action",
            "node_id",
            "value",
            "source_origin",
        ],
    )?;

    let target_id = require_non_empty_string(obj, "target_id")?;

    let axtree_rev_val = obj
        .get("axtree_rev")
        .ok_or_else(|| ValidationError("missing required parameter 'axtree_rev'".to_owned()))?;
    let axtree_rev_i = parse_exact_integer(axtree_rev_val, "axtree_rev")?;
    if axtree_rev_i < 1 || axtree_rev_i > i128::from(u64::MAX) {
        return Err(ValidationError(format!(
            "parameter 'axtree_rev' must be an integer >= 1, got {axtree_rev_i}"
        )));
    }
    let axtree_rev = axtree_rev_i as u64;

    let action_val = obj
        .get("action")
        .ok_or_else(|| ValidationError("missing required parameter 'action'".to_owned()))?;
    let action = match action_val.as_str() {
        Some("click") => ActionKind::Click,
        Some("type") => ActionKind::Type,
        Some("scroll") => ActionKind::Scroll,
        Some("select") => ActionKind::Select,
        Some("press_key") => ActionKind::PressKey,
        Some("navigate") => ActionKind::Navigate,
        _ => {
            return Err(ValidationError(
                "parameter 'action' must be one of: \"click\", \"type\", \"scroll\", \"select\", \"press_key\", \"navigate\""
                    .to_owned(),
            ))
        }
    };

    let node_id = match obj.get("node_id") {
        None => None,
        Some(v) => {
            let n = parse_exact_integer(v, "node_id")?;
            if n < 1 || n > i128::from(u32::MAX) {
                return Err(ValidationError(format!(
                    "parameter 'node_id' must be an integer >= 1, got {n}"
                )));
            }
            Some(n as u32)
        }
    };

    let value = optional_string(obj, "value")?;
    let source_origin = optional_string(obj, "source_origin")?;

    Ok(ActInput {
        target_id,
        axtree_rev,
        action,
        node_id,
        value,
        source_origin,
    })
}

fn parse_sidepanel_control(
    obj: &Map<String, Value>,
) -> Result<SidePanelControlInput, ValidationError> {
    reject_unknown_fields(obj, &["action", "url", "ai_read_enabled"])?;

    let action_val = obj
        .get("action")
        .ok_or_else(|| ValidationError("missing required parameter 'action'".to_owned()))?;
    let action = match action_val.as_str() {
        Some("open") => SidePanelAction::Open,
        Some("close") => SidePanelAction::Close,
        Some("navigate") => SidePanelAction::Navigate,
        Some("toggle_ai_read") => SidePanelAction::ToggleAiRead,
        _ => {
            return Err(ValidationError(
                "parameter 'action' must be one of: \"open\", \"close\", \"navigate\", \"toggle_ai_read\""
                    .to_owned(),
            ))
        }
    };

    let url = optional_string(obj, "url")?;
    let ai_read_enabled = match obj.get("ai_read_enabled") {
        None => None,
        Some(v) => Some(v.as_bool().ok_or_else(|| {
            ValidationError("parameter 'ai_read_enabled' must be a boolean".to_owned())
        })?),
    };

    if let Some(ref raw_url) = url {
        validate_navigation_uri(raw_url)?;
    }

    match action {
        SidePanelAction::Navigate if url.is_none() => {
            return Err(ValidationError(
                "parameter 'url' is required when action is 'navigate'".to_owned(),
            ));
        }
        SidePanelAction::ToggleAiRead if ai_read_enabled.is_none() => {
            return Err(ValidationError(
                "parameter 'ai_read_enabled' is required when action is 'toggle_ai_read'"
                    .to_owned(),
            ));
        }
        _ => {}
    }

    Ok(SidePanelControlInput {
        action,
        url,
        ai_read_enabled,
    })
}

fn validate_navigation_uri(raw: &str) -> Result<(), ValidationError> {
    if raw.trim().is_empty() {
        return Err(ValidationError(
            "parameter 'url' must be a valid non-empty URI".to_owned(),
        ));
    }
    let parsed = Url::parse(raw)
        .map_err(|e| ValidationError(format!("parameter 'url' is not a valid URI: {e}")))?;

    match parsed.scheme() {
        "http" | "https" => {
            if parsed.host_str().is_none() {
                return Err(ValidationError(
                    "parameter 'url' must include a valid host".to_owned(),
                ));
            }
            Ok(())
        }
        "about" => Ok(()),
        scheme => Err(ValidationError(format!(
            "parameter 'url' uses disallowed URI scheme '{scheme}'"
        ))),
    }
}

fn parse_shields_control(obj: &Map<String, Value>) -> Result<ShieldsControlInput, ValidationError> {
    reject_unknown_fields(obj, &["origin", "mode"])?;

    let raw_origin = require_non_empty_string(obj, "origin")?;
    let origin = validate_and_normalize_origin(&raw_origin)?;

    let mode = match obj.get("mode") {
        None => None,
        Some(v) => match v.as_str() {
            Some("standard") => Some(ShieldMode::Standard),
            Some("aggressive") => Some(ShieldMode::Aggressive),
            Some("paused") => Some(ShieldMode::Paused),
            _ => {
                return Err(ValidationError(
                    "parameter 'mode' must be one of: \"standard\", \"aggressive\", \"paused\""
                        .to_owned(),
                ))
            }
        },
    };

    Ok(ShieldsControlInput { origin, mode })
}

fn validate_and_normalize_origin(raw: &str) -> Result<String, ValidationError> {
    let parsed = Url::parse(raw).map_err(|e| {
        ValidationError(format!(
            "parameter 'origin' must be a valid origin (scheme + host + optional port): {e}"
        ))
    })?;

    if !matches!(parsed.scheme(), "http" | "https") {
        return Err(ValidationError(format!(
            "parameter 'origin' must use http or https scheme, got '{}'",
            parsed.scheme()
        )));
    }
    if parsed.host_str().is_none() {
        return Err(ValidationError(
            "parameter 'origin' must contain a host".to_owned(),
        ));
    }
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(ValidationError(
            "parameter 'origin' must not contain userinfo".to_owned(),
        ));
    }
    if parsed.query().is_some() || parsed.fragment().is_some() {
        return Err(ValidationError(
            "parameter 'origin' must not contain query or fragment".to_owned(),
        ));
    }
    if parsed.path() != "/" && !parsed.path().is_empty() {
        return Err(ValidationError(
            "parameter 'origin' must not contain a path".to_owned(),
        ));
    }

    Ok(parsed.origin().ascii_serialization())
}

fn parse_run_dsl(obj: &Map<String, Value>) -> Result<RunDslInput, ValidationError> {
    reject_unknown_fields(obj, &["dsl_source", "max_steps"])?;

    let dsl_source = require_non_empty_string(obj, "dsl_source")?;

    let max_steps = match obj.get("max_steps") {
        None => DEFAULT_DSL_MAX_STEPS,
        Some(v) => {
            let n = parse_exact_integer(v, "max_steps")?;
            if n < i128::from(MIN_DSL_MAX_STEPS) || n > i128::from(MAX_DSL_MAX_STEPS) {
                return Err(ValidationError(format!(
                    "parameter 'max_steps' must be between {MIN_DSL_MAX_STEPS} and {MAX_DSL_MAX_STEPS}, got {n}"
                )));
            }
            n as u8
        }
    };

    Ok(RunDslInput {
        dsl_source,
        max_steps,
    })
}
