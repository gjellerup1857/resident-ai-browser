//! `prism-mcp`: Native local MCP Server (`stdio` and `127.0.0.1` Streamable HTTP) exposing the
//! 6 Project Prism browser tools defined in `contracts/mcp/prism-mcp.schema.json`.
//!
//! # Security Invariants
//! - Exposes **exactly 6 tools** (`prism_list_targets`, `prism_read_page`, `prism_act`,
//!   `prism_sidepanel_control`, `prism_shields_control`, `prism_run_dsl`). Security policy
//!   mutation (`update_security_policy`) is never exposed over MCP.
//! - Enforces `additionalProperties: false` and contract bounds (including `max_steps <= 15`)
//!   before invoking [`PrismBackend`].
//! - Local HTTP server binds strictly to `127.0.0.1`, writes a CSPRNG 256-bit Bearer Token to an
//!   isolated `0o600` file, verifies tokens in constant time, and rejects DNS Rebinding via strict
//!   `Host` and `Origin` header validation.

pub mod error;
pub mod http;
pub mod protocol;
pub mod schema;
pub mod stdio;
pub mod token;
pub mod types;

pub use error::{jsonrpc_code, McpBackendError, McpErrorCode, ToolErrorPayload, TransportError};
pub use http::{
    start_http_server, validate_host_header, validate_origin_header, HttpServerConfig,
    HttpServerHandle,
};
pub use protocol::{JsonRpcError, JsonRpcResponse, McpServer};
pub use schema::{
    tool_definitions, validate_tool_call, McpToolDefinition, ValidatedToolCall, ValidationError,
    ALLOWED_TOOL_NAMES, DEFAULT_DSL_MAX_STEPS, DEFAULT_READ_MAX_TOKENS, MAX_DSL_MAX_STEPS,
    MAX_READ_MAX_TOKENS, MIN_DSL_MAX_STEPS, MIN_READ_MAX_TOKENS,
};
pub use stdio::{serve_process_stdio, serve_stdio};
pub use token::{constant_time_eq, verify_token_file_permissions, BearerToken, TOKEN_FILE_MODE};
pub use types::{
    ActInput, ActOutput, ActionKind, BrowserTarget, ListTargetsOutput, PrismBackend, ReadMode,
    ReadPageInput, ReadPageOutput, RiskTier, RunDslInput, RunDslOutput, ShieldMode,
    ShieldsControlInput, ShieldsControlOutput, SidePanelAction, SidePanelControlInput,
    SidePanelControlOutput, TargetKind,
};

pub fn crate_name() -> &'static str {
    "prism-mcp"
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_sanity() {
        assert_eq!(crate_name(), "prism-mcp");
    }

    #[test]
    fn contract_exposes_exactly_six_tools_and_no_security_mutation() {
        let defs = tool_definitions();
        assert_eq!(defs.len(), 6);
        let names: Vec<&str> = defs.iter().map(|d| d.name.as_str()).collect();
        assert_eq!(names, ALLOWED_TOOL_NAMES);

        for def in defs {
            assert!(
                !schema::is_forbidden_security_tool_name(&def.name),
                "forbidden security tool leaked into tools/list: {}",
                def.name
            );
            assert_eq!(
                def.input_schema.get("additionalProperties"),
                Some(&serde_json::Value::Bool(false)),
                "tool {} must enforce additionalProperties: false",
                def.name
            );
        }
    }

    #[test]
    fn constant_time_eq_checks_exact_match_and_length() {
        assert!(constant_time_eq(b"abcdef0123", b"abcdef0123"));
        assert!(!constant_time_eq(b"abcdef0123", b"abcdef0124"));
        assert!(!constant_time_eq(b"abcdef0123", b"abcdef012"));
        assert!(!constant_time_eq(b"abcdef0123", b"abcdef01234"));
    }

    #[test]
    fn host_and_origin_dns_rebinding_checks() {
        assert!(validate_host_header(&["127.0.0.1:8787".to_owned()], 8787));
        assert!(validate_host_header(&["localhost:8787".to_owned()], 8787));
        assert!(validate_host_header(&["LOCALHOST:8787".to_owned()], 8787));

        // Reject missing, wrong port, duplicate, wildcard, and rebinding hosts.
        assert!(!validate_host_header(&[], 8787));
        assert!(!validate_host_header(&["127.0.0.1:9999".to_owned()], 8787));
        assert!(!validate_host_header(&["127.0.0.1".to_owned()], 8787));
        assert!(!validate_host_header(&["evil.com:8787".to_owned()], 8787));
        assert!(!validate_host_header(
            &["127.0.0.1.evil.com:8787".to_owned()],
            8787
        ));
        assert!(!validate_host_header(
            &["localhost.evil.com:8787".to_owned()],
            8787
        ));
        assert!(!validate_host_header(&["0.0.0.0:8787".to_owned()], 8787));
        assert!(!validate_host_header(
            &["127.0.0.1:8787".to_owned(), "evil.com:8787".to_owned()],
            8787
        ));

        // Origin checks.
        assert!(validate_origin_header(&[]));
        assert!(validate_origin_header(
            &["http://127.0.0.1:8787".to_owned()]
        ));
        assert!(validate_origin_header(
            &["http://localhost:3000".to_owned()]
        ));
        assert!(validate_origin_header(&[
            "https://localhost:8443".to_owned()
        ]));

        assert!(!validate_origin_header(&["https://evil.com".to_owned()]));
        assert!(!validate_origin_header(&[
            "http://localhost.evil.com".to_owned()
        ]));
        assert!(!validate_origin_header(&[
            "http://127.0.0.1.evil.com".to_owned()
        ]));
        assert!(!validate_origin_header(&["null".to_owned()]));
        assert!(!validate_origin_header(&["file:///etc/passwd".to_owned()]));
        assert!(!validate_origin_header(&[
            "http://127.0.0.1:8787/extra".to_owned()
        ]));
        assert!(!validate_origin_header(&[
            "http://127.0.0.1:8787".to_owned(),
            "https://evil.com".to_owned()
        ]));
    }
}
