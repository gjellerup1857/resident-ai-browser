//! Standalone lightweight `prism-mcp-stdio` CLI binary (Cross-Platform MCP PRD §3.1).
//!
//! Designed for zero-configuration local MCP integration with Cursor, Claude Desktop, Codex,
//! Windsurf, and Gemini CLI over newline-delimited JSON-RPC 2.0 `stdio`:
//! - Automatically enables MCP extensions (debug tools, DOM subscriptions, Zero-Code Web-to-MCP
//!   custom DSL tools).
//! - Automatically discovers a live `Prism.app` instance via the `0o600`
//!   `~/.prism/session_bridge.json` file (or `--session-bridge-file` / `PRISM_SESSION_BRIDGE_*`)
//!   using `HybridSessionBackend` + `AuthenticatedSessionBridgeClient`, transparently falling back
//!   to the local embedded `PrismEngine` when `Prism.app` is not running.
//!
//! # Security & Stdio Purity Invariants
//! - NEVER emits logs, banners, or plaintext bearer tokens to `stdout` during stdio operation
//!   (stdout is strictly reserved for JSON-RPC 2.0 frames, except explicit `--help` / `--version`).
//! - Uses a strict fail-closed `NativeSecurityUiCallback` so local fallback never silently approves
//!   Red-tier or cross-origin/cross-pane tainted actions without native human confirmation.
//! - NEVER exposes `update_security_policy` or any security-weakening tool.

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::Arc;

use prism_core::{NativeSecurityUiCallback, PrismEngine, RedActionPrompt};
use prism_mcp::{
    serve_process_stdio, AuthenticatedSessionBridgeClient, CustomToolRegistry,
    HybridSessionBackend, McpServer, McpServerConfig, PrismBackend, PrismExtensionBackend,
    SessionBridgeDiscoveryConfig,
};

const SERVER_NAME: &str = "prism-mcp-stdio";
const SERVER_VERSION: &str = env!("CARGO_PKG_VERSION");

/// Strict fail-closed callback for headless stdio fallback when no live `Prism.app` is attached.
struct FailClosedSecurityUiCallback;

impl NativeSecurityUiCallback for FailClosedSecurityUiCallback {
    fn request_red_action_approval(&self, _prompt: RedActionPrompt) -> bool {
        false
    }
}

#[derive(Debug, Clone)]
struct CliConfig {
    data_dir: String,
    zero_ai_config: Option<PathBuf>,
    session_bridge_file: Option<PathBuf>,
    custom_tools_file: Option<PathBuf>,
}

enum ParseOutcome {
    Run(CliConfig),
    Help,
    Version,
}

fn default_data_dir() -> String {
    #[cfg(target_os = "macos")]
    {
        if let Some(home) = std::env::var_os("HOME").filter(|h| !h.is_empty()) {
            return PathBuf::from(home)
                .join("Library")
                .join("Application Support")
                .join("ProjectPrism")
                .to_string_lossy()
                .into_owned();
        }
    }

    #[cfg(target_os = "windows")]
    {
        if let Some(local_app_data) = std::env::var_os("LOCALAPPDATA").filter(|v| !v.is_empty()) {
            return PathBuf::from(local_app_data)
                .join("ProjectPrism")
                .to_string_lossy()
                .into_owned();
        }
        if let Some(profile) = std::env::var_os("USERPROFILE").filter(|v| !v.is_empty()) {
            return PathBuf::from(profile)
                .join(".prism")
                .join("data")
                .to_string_lossy()
                .into_owned();
        }
    }

    #[cfg(all(unix, not(target_os = "macos")))]
    {
        if let Some(xdg) = std::env::var_os("XDG_DATA_HOME").filter(|v| !v.is_empty()) {
            return PathBuf::from(xdg)
                .join("project-prism")
                .to_string_lossy()
                .into_owned();
        }
        if let Some(home) = std::env::var_os("HOME").filter(|h| !h.is_empty()) {
            return PathBuf::from(home)
                .join(".local")
                .join("share")
                .join("project-prism")
                .to_string_lossy()
                .into_owned();
        }
    }

    ":memory:".to_owned()
}

fn print_help() {
    println!(
        "{SERVER_NAME} {SERVER_VERSION} — Project Prism Lightweight Local MCP Stdio Bridge\n\
\n\
USAGE:\n\
    {SERVER_NAME} [OPTIONS]\n\
\n\
OPTIONS:\n\
    --data-dir <dir>              PrismEngine SQLite & audit log directory, or ':memory:'\n\
    --zero-ai-config <path>       Path to zero_ai_domains.toml\n\
                                  (default: auto-discover ../Resources or contracts/security)\n\
    --session-bridge-file <path>  Path to 0600 session_bridge.json for live Prism.app forwarding\n\
                                  (default: auto-discover ~/.prism/session_bridge.json)\n\
    --custom-tools-file <path>    Path to Zero-Code Web-to-MCP custom_mcp_tools.json\n\
                                  (default: ~/.prism/custom_mcp_tools.json)\n\
    -h, --help                    Show this help message\n\
    -V, --version                 Show version information\n\
\n\
DEFAULTS & SECURITY:\n\
    - Runs strictly over JSON-RPC 2.0 stdio with MCP extensions enabled out of the box.\n\
    - Forwards to a live Prism.app via 0600 session_bridge.json and falls back to local PrismEngine.\n\
    - Never writes logs or tokens to stdout; never exposes update_security_policy."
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

    let mut data_dir = default_data_dir();
    let mut zero_ai_config: Option<PathBuf> = None;
    let mut session_bridge_file: Option<PathBuf> = None;
    let mut custom_tools_file: Option<PathBuf> = None;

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
            "--data-dir" => {
                data_dir = next_arg_value(flag, inline, &mut iter)?;
            }
            "--zero-ai-config" => {
                let value = next_arg_value(flag, inline, &mut iter)?;
                zero_ai_config = Some(PathBuf::from(value));
            }
            "--session-bridge-file" => {
                let value = next_arg_value(flag, inline, &mut iter)?;
                session_bridge_file = Some(PathBuf::from(value));
            }
            "--custom-tools-file" => {
                let value = next_arg_value(flag, inline, &mut iter)?;
                custom_tools_file = Some(PathBuf::from(value));
            }
            other => {
                return Err(format!(
                    "unknown argument '{other}' (run with --help for usage)"
                ));
            }
        }
    }

    Ok(ParseOutcome::Run(CliConfig {
        data_dir,
        zero_ai_config,
        session_bridge_file,
        custom_tools_file,
    }))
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

    // 1. macOS `.app` bundle layout: `Prism.app/Contents/MacOS/prism-mcp-stdio`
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

            // 2. Workspace build layout (`target/debug/prism-mcp-stdio` or `target/release/...`)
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

async fn wait_for_shutdown_signal() {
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
                }
            }
            (Some(term), None) => {
                tokio::select! {
                    _ = term.recv() => {}
                    _ = tokio::signal::ctrl_c() => {}
                }
            }
            (None, Some(int)) => {
                let _ = int.recv().await;
            }
            (None, None) => {
                let _ = tokio::signal::ctrl_c().await;
            }
        }
    }

    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}

fn build_stdio_mcp_server(
    engine: Arc<PrismEngine>,
    cfg: &CliConfig,
) -> Result<Arc<McpServer>, String> {
    let discovery = match cfg.session_bridge_file.as_ref() {
        Some(path) => SessionBridgeDiscoveryConfig::from_file(path),
        None => SessionBridgeDiscoveryConfig::standard(),
    };
    let bridge_client = AuthenticatedSessionBridgeClient::with_discovery(discovery);
    let hybrid = Arc::new(HybridSessionBackend::new(bridge_client, engine, None));
    let backend: Arc<dyn PrismBackend> = Arc::clone(&hybrid) as Arc<dyn PrismBackend>;
    let ext_backend: Arc<dyn PrismExtensionBackend> = hybrid;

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

    Ok(Arc::new(server.with_extension_backend(ext_backend)))
}

async fn run_stdio(cfg: CliConfig) -> Result<(), String> {
    let zero_ai_path = resolve_zero_ai_config_path(cfg.zero_ai_config.as_deref())?;
    let engine = Arc::new(PrismEngine::new(
        cfg.data_dir.clone(),
        zero_ai_path,
        Box::new(FailClosedSecurityUiCallback),
    ));

    let mcp_server = build_stdio_mcp_server(engine, &cfg)?;

    tokio::select! {
        res = serve_process_stdio(mcp_server) => {
            res.map_err(|err| format!("stdio transport error: {err}"))?;
        }
        _ = wait_for_shutdown_signal() => {}
    }
    Ok(())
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
            let runtime = match tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            {
                Ok(rt) => rt,
                Err(err) => {
                    eprintln!("{SERVER_NAME}: failed to build tokio runtime: {err}");
                    return ExitCode::FAILURE;
                }
            };

            match runtime.block_on(run_stdio(cfg)) {
                Ok(()) => ExitCode::SUCCESS,
                Err(err) => {
                    eprintln!("{SERVER_NAME}: {err}");
                    ExitCode::FAILURE
                }
            }
        }
    }
}
