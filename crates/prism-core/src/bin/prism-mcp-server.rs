//! Standalone local `prism-mcp-server` binary for Project Prism for macOS.
//!
//! By default exposes ONLY the 6 contract tools defined in `contracts/mcp/prism-mcp.schema.json`
//! over local `stdio` or `127.0.0.1`-only Streamable HTTP (`0o600` ephemeral 256-bit Bearer Token
//! with DNS Rebinding `Host`/`Origin` enforcement).
//!
//! Opt-in `--enable-extensions` / `--custom-tools-file` enables frontend debug tools, DOM
//! subscription pushes (`GET /mcp/events` SSE + `stdio`), Zero-Code Web-to-MCP custom DSL tools,
//! and Authenticated Session Bridge forwarding to a live `Prism.app` instance (with automatic
//! fallback to the local `PrismEngine` when no live app is running).
//!
//! # Security Invariants
//! - NEVER binds outside `127.0.0.1` (no configurable bind host).
//! - NEVER prints or writes any plaintext Bearer Token to `stdout`, `stderr`, or `--ready-file`.
//! - Uses a strict fail-closed `NativeSecurityUiCallback` (always returns `false`) so Red-tier
//!   actions without human native macOS `NSPanel` approval are deterministically blocked with
//!   `ERR_USER_REJECTED_RED_ACTION` / `ERR_TAINT_CROSS_ORIGIN`.
//! - NEVER exposes `update_security_policy` or any security-weakening tool.

use std::ffi::OsString;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::Arc;

use prism_core::{InteractiveNodeMeta, NativeSecurityUiCallback, PrismEngine, RedActionPrompt};
use prism_mcp::{
    serve_process_stdio, start_http_server, validate_public_hostname,
    AuthenticatedSessionBridgeClient, CustomToolRegistry, HttpServerConfig, HybridSessionBackend,
    McpServer, McpServerConfig, PrismBackend, PrismExtensionBackend, RemoteMcpOAuthConfig,
    RemoteOAuthManager, SessionBridgeDiscoveryConfig,
};
use serde_json::json;

const SERVER_NAME: &str = "prism-mcp-server";
const SERVER_VERSION: &str = env!("CARGO_PKG_VERSION");

/// Strict fail-closed callback for headless / standalone MCP server mode.
///
/// Without a human clicking approve in the unforgeable native macOS AppKit `NSPanel`,
/// every Red-tier or cross-origin/cross-pane tainted action is rejected.
struct FailClosedSecurityUiCallback;

impl NativeSecurityUiCallback for FailClosedSecurityUiCallback {
    fn request_red_action_approval(&self, _prompt: RedActionPrompt) -> bool {
        false
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TransportMode {
    Stdio,
    Http,
}

#[derive(Debug, Clone)]
struct CliConfig {
    transport: TransportMode,
    port: u16,
    token_file: Option<PathBuf>,
    data_dir: String,
    zero_ai_config: Option<PathBuf>,
    ready_file: Option<PathBuf>,
    seed_demo_targets: bool,
    enable_extensions: bool,
    custom_tools_file: Option<PathBuf>,
    session_bridge_file: Option<PathBuf>,
    remote_mode: bool,
    allowed_public_host: Option<String>,
    public_base_path: Option<String>,
    oauth_state_file: Option<PathBuf>,
    parent_pid: Option<u32>,
}

enum ParseOutcome {
    Run(Box<CliConfig>),
    Help,
    Version,
}

fn default_data_dir() -> String {
    if let Some(home) = std::env::var_os("HOME").filter(|h| !h.is_empty()) {
        return PathBuf::from(home)
            .join("Library")
            .join("Application Support")
            .join("ProjectPrism")
            .to_string_lossy()
            .into_owned();
    }
    ":memory:".to_owned()
}

fn print_help() {
    println!(
        "{SERVER_NAME} {SERVER_VERSION} — Project Prism Native Local MCP Server (macOS v1.0)\n\
\n\
USAGE:\n\
    {SERVER_NAME} [OPTIONS]\n\
\n\
OPTIONS:\n\
    --transport <stdio|http>      Transport mode (default: stdio)\n\
    --port <u16>                  Loopback TCP port for HTTP mode on 127.0.0.1 (default: 0)\n\
    --token-file <path>           Path for 0600 ephemeral 256-bit Bearer Token file\n\
                                  (default: <data-dir>/mcp-bearer.token)\n\
    --data-dir <dir>              PrismEngine SQLite & audit log directory, or ':memory:'\n\
    --zero-ai-config <path>       Path to zero_ai_domains.toml\n\
                                  (default: auto-discover ../Resources or contracts/security)\n\
    --ready-file <path>           Atomically write HTTP readiness JSON (bind_addr, token_file, pid)\n\
                                  NEVER contains any plaintext Bearer Token\n\
    --seed-demo-targets           Preload demo normal tab & Zero-AI Chase banking tab\n\
    --enable-extensions           Enable debug tools, DOM subscriptions, custom DSL tools,\n\
                                  and live Prism.app Authenticated Session Bridge forwarding\n\
    --custom-tools-file <path>    Path to Zero-Code Web-to-MCP custom_mcp_tools.json\n\
                                  (implies --enable-extensions; default: ~/.prism/custom_mcp_tools.json)\n\
    --session-bridge-file <path>  Path to 0600 session_bridge.json for live Prism.app forwarding\n\
                                  (default: ~/.prism/session_bridge.json)\n\
    --remote-mode                 Enable opt-in Remote MCP OAuth 2.1 (PKCE S256 + DCR) gateway\n\
                                  over HTTP while still binding strictly to 127.0.0.1\n\
    --allowed-public-host <fqdn>  Public tunnel hostname allowed in Host/Origin headers when\n\
                                  --remote-mode is active (required with --remote-mode)\n\
    --public-base-path <path>     Optional path prefix for multi-tenant relays (e.g. /d/<device_id>)\n\
    --oauth-state-file <path>     Optional 0600 JSON path persisting Remote OAuth clients/tokens\n\
                                  across restarts for fixed-domain tunnels (wiped on Kill Switch)\n\
    --parent-pid <pid>            Exit gracefully if the supervising parent process terminates\n\
    -h, --help                    Show this help message\n\
    -V, --version                 Show version information\n\
\n\
SECURITY:\n\
    - HTTP transport is strictly hardcoded to 127.0.0.1 with Host/Origin DNS Rebinding checks.\n\
    - Default mode exposes only the 6 contract tools; update_security_policy is never exposed.\n\
    - Red-tier actions default to fail-closed rejection without native AppKit NSPanel approval."
    );
}

fn split_flag_value(arg: &str) -> (&str, Option<&str>) {
    match arg.split_once('=') {
        Some((flag, val)) => (flag, Some(val)),
        None => (arg, None),
    }
}

fn next_arg_value<I>(flag: &str, inline: Option<&str>, iter: &mut I) -> Result<String, String>
where
    I: Iterator<Item = OsString>,
{
    if let Some(val) = inline {
        if val.is_empty() {
            return Err(format!("option '{flag}' requires a non-empty value"));
        }
        return Ok(val.to_owned());
    }
    let Some(raw) = iter.next() else {
        return Err(format!("option '{flag}' requires a value"));
    };
    let s = raw
        .into_string()
        .map_err(|_| format!("option '{flag}' value must be valid UTF-8"))?;
    if s.is_empty() {
        return Err(format!("option '{flag}' requires a non-empty value"));
    }
    Ok(s)
}

fn parse_cli_args<I>(args: I) -> Result<ParseOutcome, String>
where
    I: IntoIterator<Item = OsString>,
{
    let mut iter = args.into_iter();
    let _program = iter.next();

    let mut transport = TransportMode::Stdio;
    let mut port: u16 = 0;
    let mut token_file: Option<PathBuf> = None;
    let mut data_dir = default_data_dir();
    let mut zero_ai_config: Option<PathBuf> = None;
    let mut ready_file: Option<PathBuf> = None;
    let mut seed_demo_targets = false;
    let mut enable_extensions = false;
    let mut custom_tools_file: Option<PathBuf> = None;
    let mut session_bridge_file: Option<PathBuf> = None;
    let mut remote_mode = false;
    let mut allowed_public_host: Option<String> = None;
    let mut public_base_path: Option<String> = None;
    let mut oauth_state_file: Option<PathBuf> = None;
    let mut parent_pid: Option<u32> = None;

    while let Some(raw_arg) = iter.next() {
        let arg = raw_arg
            .into_string()
            .map_err(|_| "CLI arguments must be valid UTF-8".to_owned())?;
        let (flag, inline) = split_flag_value(&arg);

        match flag {
            "-h" | "--help" => {
                if inline.is_some() {
                    return Err(format!("option '{flag}' does not accept a value"));
                }
                return Ok(ParseOutcome::Help);
            }
            "-V" | "--version" => {
                if inline.is_some() {
                    return Err(format!("option '{flag}' does not accept a value"));
                }
                return Ok(ParseOutcome::Version);
            }
            "--transport" => {
                let value = next_arg_value(flag, inline, &mut iter)?;
                transport = match value.to_ascii_lowercase().as_str() {
                    "stdio" => TransportMode::Stdio,
                    "http" => TransportMode::Http,
                    other => {
                        return Err(format!(
                            "invalid --transport '{other}': expected 'stdio' or 'http'"
                        ));
                    }
                };
            }
            "--port" => {
                let value = next_arg_value(flag, inline, &mut iter)?;
                port = value.parse::<u16>().map_err(|_| {
                    format!("invalid --port '{value}': expected an integer in 0..=65535")
                })?;
            }
            "--token-file" => {
                let value = next_arg_value(flag, inline, &mut iter)?;
                token_file = Some(PathBuf::from(value));
            }
            "--data-dir" => {
                data_dir = next_arg_value(flag, inline, &mut iter)?;
            }
            "--zero-ai-config" => {
                let value = next_arg_value(flag, inline, &mut iter)?;
                zero_ai_config = Some(PathBuf::from(value));
            }
            "--ready-file" => {
                let value = next_arg_value(flag, inline, &mut iter)?;
                ready_file = Some(PathBuf::from(value));
            }
            "--seed-demo-targets" => {
                if inline.is_some() {
                    return Err(format!("option '{flag}' does not accept a value"));
                }
                seed_demo_targets = true;
            }
            "--enable-extensions" => {
                if inline.is_some() {
                    return Err(format!("option '{flag}' does not accept a value"));
                }
                enable_extensions = true;
            }
            "--custom-tools-file" => {
                let value = next_arg_value(flag, inline, &mut iter)?;
                custom_tools_file = Some(PathBuf::from(value));
                enable_extensions = true;
            }
            "--session-bridge-file" => {
                let value = next_arg_value(flag, inline, &mut iter)?;
                session_bridge_file = Some(PathBuf::from(value));
            }
            "--remote-mode" => {
                if inline.is_some() {
                    return Err(format!("option '{flag}' does not accept a value"));
                }
                remote_mode = true;
            }
            "--allowed-public-host" => {
                let value = next_arg_value(flag, inline, &mut iter)?;
                allowed_public_host = Some(value);
            }
            "--public-base-path" => {
                let value = next_arg_value(flag, inline, &mut iter)?;
                public_base_path = Some(value);
            }
            "--oauth-state-file" => {
                let value = next_arg_value(flag, inline, &mut iter)?;
                oauth_state_file = Some(PathBuf::from(value));
            }
            "--parent-pid" => {
                let value = next_arg_value(flag, inline, &mut iter)?;
                let parsed = value.parse::<u32>().map_err(|_| {
                    format!("invalid --parent-pid '{value}': expected a positive integer PID")
                })?;
                if parsed <= 1 {
                    return Err(format!(
                        "invalid --parent-pid '{value}': PID must be greater than 1"
                    ));
                }
                parent_pid = Some(parsed);
            }
            "--host" | "--bind" | "--bind-addr" => {
                return Err(format!(
                    "option '{flag}' is forbidden: prism-mcp-server binds strictly to 127.0.0.1"
                ));
            }
            other => {
                return Err(format!(
                    "unknown argument '{other}' (run with --help for usage)"
                ));
            }
        }
    }

    if remote_mode {
        if transport != TransportMode::Http {
            return Err("--remote-mode requires --transport http".to_owned());
        }
        if allowed_public_host.is_none() {
            return Err("--remote-mode requires --allowed-public-host <fqdn>".to_owned());
        }
    }

    Ok(ParseOutcome::Run(Box::new(CliConfig {
        transport,
        port,
        token_file,
        data_dir,
        zero_ai_config,
        ready_file,
        seed_demo_targets,
        enable_extensions,
        custom_tools_file,
        session_bridge_file,
        remote_mode,
        allowed_public_host,
        public_base_path,
        oauth_state_file,
        parent_pid,
    })))
}

fn resolve_zero_ai_config_path(explicit: Option<&Path>) -> Result<String, String> {
    if let Some(path) = explicit {
        if !path.is_file() {
            return Err(format!(
                "--zero-ai-config file does not exist or is not a regular file: {}",
                path.display()
            ));
        }
        return Ok(path.to_string_lossy().into_owned());
    }

    // 1. macOS `.app` bundle layout: `Prism.app/Contents/MacOS/prism-mcp-server`
    //    -> `Prism.app/Contents/Resources/zero_ai_domains.toml`
    if let Ok(exe_path) = std::env::current_exe() {
        if let Some(exe_dir) = exe_path.parent() {
            let bundle_res = exe_dir
                .join("..")
                .join("Resources")
                .join("zero_ai_domains.toml");
            if bundle_res.is_file() {
                return Ok(bundle_res.to_string_lossy().into_owned());
            }

            // 2. Workspace build layout (`target/debug/prism-mcp-server` or `target/workers/...`)
            let mut ancestor = Some(exe_dir);
            for _ in 0..6 {
                let Some(dir) = ancestor else {
                    break;
                };
                let candidate = dir
                    .join("contracts")
                    .join("security")
                    .join("zero_ai_domains.toml");
                if candidate.is_file() {
                    return Ok(candidate.to_string_lossy().into_owned());
                }
                ancestor = dir.parent();
            }
        }
    }

    // 3. Relative to current working directory
    if let Ok(cwd) = std::env::current_dir() {
        let mut ancestor = Some(cwd.as_path());
        for _ in 0..4 {
            let Some(dir) = ancestor else {
                break;
            };
            let candidate = dir
                .join("contracts")
                .join("security")
                .join("zero_ai_domains.toml");
            if candidate.is_file() {
                return Ok(candidate.to_string_lossy().into_owned());
            }
            ancestor = dir.parent();
        }
    }

    // 4. Empty string triggers PrismEngine's embedded fail-closed contract TOML fallback.
    Ok(String::new())
}

fn resolve_token_file_path(explicit: Option<&Path>, data_dir: &str) -> PathBuf {
    if let Some(path) = explicit {
        return path.to_path_buf();
    }
    let trimmed = data_dir.trim();
    if trimmed.is_empty() || trimmed == ":memory:" {
        return std::env::temp_dir().join(format!("prism-mcp-bearer-{}.token", std::process::id()));
    }
    PathBuf::from(trimmed).join("mcp-bearer.token")
}

/// Atomically writes HTTP readiness metadata JSON (`bind_addr`, `token_file`, `pid`).
///
/// SECURITY INVARIANT: Never writes any bearer token secret into the ready file.
fn write_ready_file_atomic(
    ready_path: &Path,
    bind_addr: &str,
    token_file_path: &Path,
) -> Result<(), String> {
    if let Some(parent) = ready_path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|err| {
                format!(
                    "failed to create parent directory for --ready-file {}: {err}",
                    ready_path.display()
                )
            })?;
        }
    }

    if let Ok(meta) = fs::symlink_metadata(ready_path) {
        if meta.file_type().is_symlink() {
            return Err(format!(
                "refusing to write --ready-file to symlink: {}",
                ready_path.display()
            ));
        }
    }

    let payload = json!({
        "bind_addr": bind_addr,
        "token_file": token_file_path.to_string_lossy(),
        "pid": std::process::id(),
    });
    let bytes = serde_json::to_vec(&payload)
        .map_err(|err| format!("failed to serialize ready-file JSON: {err}"))?;

    let parent_dir = ready_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let file_name = ready_path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("prism-mcp-ready.json");
    let tmp_path = parent_dir.join(format!(".{file_name}.tmp.{}", std::process::id()));

    let mut tmp_opts = OpenOptions::new();
    tmp_opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        tmp_opts.mode(0o600);
    }

    let mut tmp_file = tmp_opts.open(&tmp_path).map_err(|err| {
        format!(
            "failed to create temporary ready-file {}: {err}",
            tmp_path.display()
        )
    })?;

    if let Err(err) = tmp_file.write_all(&bytes).and_then(|_| tmp_file.sync_all()) {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!(
            "failed to write temporary ready-file {}: {err}",
            tmp_path.display()
        ));
    }
    drop(tmp_file);

    fs::rename(&tmp_path, ready_path).map_err(|err| {
        let _ = fs::remove_file(&tmp_path);
        format!(
            "failed to atomically move ready-file into {}: {err}",
            ready_path.display()
        )
    })
}

/// Seeds deterministic demo targets for local MCP client verification & E2E testing:
/// - Active normal main tab: `https://docs.projectprism.test/guide` (with safe + payment Red nodes)
/// - Zero-AI banking tab: `https://secure.chase.com/account` (hard-blocked, 0 bytes leaked)
fn seed_demo_targets(engine: &PrismEngine) {
    let guide_url = "https://docs.projectprism.test/guide";
    let guide_title = "Project Prism Documentation Guide";
    engine.register_main_tab("tab-demo-guide", guide_url, guide_title, true);
    let _ = engine.update_target_snapshot(
        "tab-demo-guide",
        Some(
            "<!DOCTYPE html><html><head><title>Project Prism Documentation Guide</title></head>\
            <body><main><h1>Project Prism Native AI Browser</h1>\
            <p>Project Prism pairs a single Rust core with a native macOS AppKit shell and local MCP server.</p>\
            <p>Use prism_read_page to extract distilled semantic Markdown or interactive AXTree nodes.</p>\
            </main></body></html>"
                .to_owned(),
        ),
        None,
        Some(vec![
            InteractiveNodeMeta {
                node_id: 1,
                backend_node_id: Some(101),
                role: "link".to_owned(),
                label: "Next Section".to_owned(),
                value: None,
                input_type: None,
                http_method_hint: None,
            },
            InteractiveNodeMeta {
                node_id: 2,
                backend_node_id: Some(102),
                role: "textbox".to_owned(),
                label: "Search Documentation".to_owned(),
                value: Some(String::new()),
                input_type: Some("text".to_owned()),
                http_method_hint: None,
            },
            InteractiveNodeMeta {
                node_id: 3,
                backend_node_id: Some(103),
                role: "button".to_owned(),
                label: "Confirm Payment".to_owned(),
                value: None,
                input_type: None,
                http_method_hint: Some("POST".to_owned()),
            },
        ]),
    );

    let bank_url = "https://secure.chase.com/account";
    let bank_title = "Chase Online Banking";
    engine.register_main_tab("tab-demo-bank", bank_url, bank_title, false);
    let _ = engine.update_target_snapshot(
        "tab-demo-bank",
        Some(
            "<!DOCTYPE html><html><head><title>Chase Online Banking</title></head>\
            <body><h1>Account Summary</h1>\
            <p>ZERO_AI_SECRET_SENTINEL_ACCOUNT_42429999</p></body></html>"
                .to_owned(),
        ),
        None,
        Some(vec![InteractiveNodeMeta {
            node_id: 1,
            backend_node_id: Some(201),
            role: "button".to_owned(),
            label: "Transfer Funds".to_owned(),
            value: None,
            input_type: None,
            http_method_hint: Some("POST".to_owned()),
        }]),
    );
}

#[cfg(unix)]
fn is_parent_process_alive(expected_parent_pid: u32) -> bool {
    extern "C" {
        fn getppid() -> i32;
        fn kill(pid: i32, sig: i32) -> i32;
    }
    let current_ppid = unsafe { getppid() };
    if current_ppid <= 1 || current_ppid as u32 != expected_parent_pid {
        return false;
    }
    let rc = unsafe { kill(expected_parent_pid as i32, 0) };
    if rc == 0 {
        return true;
    }
    std::io::Error::last_os_error().raw_os_error() != Some(3) // ESRCH = 3 on macOS/Linux
}

async fn wait_for_parent_exit(expected_parent_pid: Option<u32>) {
    let Some(pid) = expected_parent_pid else {
        std::future::pending::<()>().await;
        return;
    };
    #[cfg(unix)]
    {
        let mut interval = tokio::time::interval(std::time::Duration::from_secs(1));
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            interval.tick().await;
            if !is_parent_process_alive(pid) {
                break;
            }
        }
    }
    #[cfg(not(unix))]
    {
        let _ = pid;
        std::future::pending::<()>().await;
    }
}

async fn wait_for_shutdown_signal(expected_parent_pid: Option<u32>) {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{signal, SignalKind};
        let mut sigterm = signal(SignalKind::terminate()).ok();
        let mut sigint = signal(SignalKind::interrupt()).ok();

        match (sigterm.as_mut(), sigint.as_mut()) {
            (Some(term), Some(int)) => {
                tokio::select! {
                    _ = term.recv() => {}
                    _ = int.recv() => {}
                    _ = wait_for_parent_exit(expected_parent_pid) => {}
                }
            }
            (Some(term), None) => {
                tokio::select! {
                    _ = term.recv() => {}
                    _ = tokio::signal::ctrl_c() => {}
                    _ = wait_for_parent_exit(expected_parent_pid) => {}
                }
            }
            (None, Some(int)) => {
                tokio::select! {
                    _ = int.recv() => {}
                    _ = wait_for_parent_exit(expected_parent_pid) => {}
                }
            }
            (None, None) => {
                tokio::select! {
                    _ = tokio::signal::ctrl_c() => {}
                    _ = wait_for_parent_exit(expected_parent_pid) => {}
                }
            }
        }
    }

    #[cfg(not(unix))]
    {
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {}
            _ = wait_for_parent_exit(expected_parent_pid) => {}
        }
    }
}

fn apply_remote_public_icon_url(server: McpServer, cfg: &CliConfig) -> McpServer {
    if cfg.remote_mode {
        if let Some(host) = cfg.allowed_public_host.as_deref() {
            let normalized = host.trim().to_ascii_lowercase();
            if validate_public_hostname(&normalized) {
                return server.with_public_icon_url(format!("https://{normalized}/icon.png"));
            }
        }
    }
    server
}

fn build_mcp_server(engine: Arc<PrismEngine>, cfg: &CliConfig) -> Result<Arc<McpServer>, String> {
    if !cfg.enable_extensions && cfg.session_bridge_file.is_none() {
        return Ok(Arc::new(apply_remote_public_icon_url(
            McpServer::new(engine),
            cfg,
        )));
    }

    let discovery = match cfg.session_bridge_file.as_ref() {
        Some(path) => SessionBridgeDiscoveryConfig::from_file(path),
        None => SessionBridgeDiscoveryConfig::standard(),
    };
    let bridge_client = AuthenticatedSessionBridgeClient::with_discovery(discovery);
    let hybrid = Arc::new(HybridSessionBackend::new(bridge_client, engine, None));
    let hybrid_clone = Arc::clone(&hybrid);
    let backend: Arc<dyn PrismBackend> = hybrid_clone;
    let ext_backend: Arc<dyn PrismExtensionBackend> = hybrid;

    if !cfg.enable_extensions {
        return Ok(Arc::new(apply_remote_public_icon_url(
            McpServer::new(backend).with_extension_backend(ext_backend),
            cfg,
        )));
    }

    let custom_tools_path = cfg
        .custom_tools_file
        .clone()
        .or_else(CustomToolRegistry::default_tools_file_path);
    let server_cfg = McpServerConfig {
        extensions_enabled: true,
        custom_tools_path,
    };

    let server = if cfg.custom_tools_file.is_some() {
        McpServer::try_with_config(backend, server_cfg)
            .map_err(|err| format!("failed to load --custom-tools-file: {err}"))?
    } else {
        McpServer::with_config(backend, server_cfg)
    };

    Ok(Arc::new(apply_remote_public_icon_url(
        server.with_extension_backend(ext_backend),
        cfg,
    )))
}

async fn run_server(cfg: CliConfig) -> Result<(), String> {
    let zero_ai_path = resolve_zero_ai_config_path(cfg.zero_ai_config.as_deref())?;
    let engine = Arc::new(PrismEngine::new(
        cfg.data_dir.clone(),
        zero_ai_path,
        Box::new(FailClosedSecurityUiCallback),
    ));

    // PRD §5.7: Remote MCP requests MUST NEVER silently auto-approve Red-tier or
    // cross-origin/cross-pane tainted actions even when local Expert Mode is active.
    if cfg.remote_mode {
        engine.set_remote_strict_red_tier(true);
    }

    if cfg.seed_demo_targets {
        seed_demo_targets(&engine);
    }

    let mcp_server = build_mcp_server(engine, &cfg)?;

    match cfg.transport {
        TransportMode::Stdio => {
            tokio::select! {
                res = serve_process_stdio(mcp_server) => {
                    res.map_err(|err| format!("stdio transport error: {err}"))?;
                }
                _ = wait_for_shutdown_signal(cfg.parent_pid) => {}
            }
            Ok(())
        }
        TransportMode::Http => {
            let token_file_path = resolve_token_file_path(cfg.token_file.as_deref(), &cfg.data_dir);
            let mut http_cfg = HttpServerConfig::new(cfg.port, token_file_path);
            if cfg.remote_mode {
                let host = cfg
                    .allowed_public_host
                    .as_deref()
                    .ok_or_else(|| "--remote-mode requires --allowed-public-host".to_owned())?;
                let mut oauth_cfg = RemoteMcpOAuthConfig::new(host)
                    .map_err(|err| format!("invalid --allowed-public-host '{host}': {err}"))?;
                if let Some(ref base_path) = cfg.public_base_path {
                    oauth_cfg = oauth_cfg.with_public_base_path(base_path).map_err(|err| {
                        format!("invalid --public-base-path '{base_path}': {err}")
                    })?;
                }
                if let Some(ref state_path) = cfg.oauth_state_file {
                    oauth_cfg = oauth_cfg.with_state_file_path(state_path);
                }
                http_cfg.remote_oauth = Some(Arc::new(RemoteOAuthManager::new(oauth_cfg)));
            }
            let handle = start_http_server(mcp_server, http_cfg)
                .await
                .map_err(|err| format!("failed to start local HTTP MCP server: {err}"))?;

            let bind_addr = handle.local_addr().to_string();
            if let Some(ready_path) = cfg.ready_file.as_deref() {
                if let Err(err) =
                    write_ready_file_atomic(ready_path, &bind_addr, handle.token_file_path())
                {
                    handle.shutdown().await;
                    return Err(err);
                }
            }

            wait_for_shutdown_signal(cfg.parent_pid).await;
            handle.shutdown().await;
            Ok(())
        }
    }
}

fn main() -> ExitCode {
    let parsed = match parse_cli_args(std::env::args_os()) {
        Ok(outcome) => outcome,
        Err(err) => {
            eprintln!("{SERVER_NAME}: {err}");
            return ExitCode::from(2);
        }
    };

    match parsed {
        ParseOutcome::Help => {
            print_help();
            ExitCode::SUCCESS
        }
        ParseOutcome::Version => {
            println!("{SERVER_NAME} {SERVER_VERSION}");
            ExitCode::SUCCESS
        }
        ParseOutcome::Run(cfg) => {
            let runtime = match tokio::runtime::Builder::new_multi_thread()
                .enable_all()
                .build()
            {
                Ok(rt) => rt,
                Err(err) => {
                    eprintln!("{SERVER_NAME}: failed to build tokio runtime: {err}");
                    return ExitCode::FAILURE;
                }
            };

            match runtime.block_on(run_server(*cfg)) {
                Ok(()) => ExitCode::SUCCESS,
                Err(err) => {
                    eprintln!("{SERVER_NAME}: {err}");
                    ExitCode::FAILURE
                }
            }
        }
    }
}
