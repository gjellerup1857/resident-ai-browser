//! End-to-end external child-process tests for the standalone `prism-mcp-server` binary.
//!
//! Spawns the real compiled `prism-mcp-server` executable via `CARGO_BIN_EXE_prism-mcp-server`
//! to simulate Cursor, Claude Desktop, and Gemini CLI connecting over:
//! 1. Local `stdio` JSON-RPC 2.0 transport (all 6 contract tools + error invariants + forbidden policy tool)
//! 2. Local `127.0.0.1` Streamable HTTP transport (`0o600` bearer token isolation, zero plaintext leakage,
//!    `401` auth enforcement, `403` DNS Rebinding `Host`/`Origin` rejection, and authorized tool execution).

use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpStream;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::thread;
use std::time::{Duration, Instant};

use serde_json::{json, Value};

const CONTRACT_SCHEMA_JSON: &str = include_str!("../../../contracts/mcp/prism-mcp.schema.json");
const ZERO_AI_SECRET_SENTINEL: &str = "ZERO_AI_SECRET_SENTINEL_ACCOUNT_42429999";

static TEST_DIR_SEQ: AtomicU64 = AtomicU64::new(1);

struct TempTestDir {
    path: PathBuf,
}

impl TempTestDir {
    fn new(prefix: &str) -> Self {
        let seq = TEST_DIR_SEQ.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!(
            "prism-mcp-e2e-{prefix}-{}-{seq}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path).expect("create temp E2E directory");
        Self { path }
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempTestDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

fn bin_path() -> &'static str {
    env!("CARGO_BIN_EXE_prism-mcp-server")
}

fn zero_ai_config_path() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../contracts/security/zero_ai_domains.toml")
}

struct StdioClient {
    child: Child,
    stdin: Option<ChildStdin>,
    stdout: BufReader<ChildStdout>,
    stderr_handle: Option<thread::JoinHandle<String>>,
}

impl StdioClient {
    fn spawn(data_dir: &Path) -> Self {
        let mut child = Command::new(bin_path())
            .args([
                "--transport",
                "stdio",
                "--data-dir",
                &data_dir.to_string_lossy(),
                "--zero-ai-config",
                &zero_ai_config_path().to_string_lossy(),
                "--seed-demo-targets",
            ])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .expect("spawn prism-mcp-server in stdio mode");

        let stdin = child.stdin.take().expect("child stdin piped");
        let stdout = BufReader::new(child.stdout.take().expect("child stdout piped"));
        let mut stderr = child.stderr.take().expect("child stderr piped");
        let stderr_handle = thread::spawn(move || {
            let mut buf = String::new();
            let _ = stderr.read_to_string(&mut buf);
            buf
        });

        Self {
            child,
            stdin: Some(stdin),
            stdout,
            stderr_handle: Some(stderr_handle),
        }
    }

    fn send_raw_line(&mut self, line: &str) {
        let stdin = self.stdin.as_mut().expect("stdin still open");
        stdin
            .write_all(line.as_bytes())
            .expect("write JSON-RPC line to child stdin");
        stdin
            .write_all(b"\n")
            .expect("write newline to child stdin");
        stdin.flush().expect("flush child stdin");
    }

    fn send_notification(&mut self, method: &str, params: Option<Value>) {
        let mut payload = json!({
            "jsonrpc": "2.0",
            "method": method,
        });
        if let Some(p) = params {
            payload["params"] = p;
        }
        self.send_raw_line(&payload.to_string());
    }

    fn call(&mut self, id: u64, method: &str, params: Value) -> Value {
        let req = json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params,
        });
        self.send_raw_line(&req.to_string());

        let mut line = String::new();
        let read_bytes = self
            .stdout
            .read_line(&mut line)
            .expect("read JSON-RPC response line from child stdout");
        assert!(
            read_bytes > 0,
            "prism-mcp-server closed stdout unexpectedly before answering request id={id}"
        );
        let parsed: Value =
            serde_json::from_str(line.trim()).expect("stdout line must be valid JSON-RPC response");
        assert_eq!(parsed["jsonrpc"], "2.0");
        assert_eq!(parsed["id"], id);
        parsed
    }

    fn call_tool(&mut self, id: u64, name: &str, arguments: Value) -> Value {
        self.call(
            id,
            "tools/call",
            json!({
                "name": name,
                "arguments": arguments,
            }),
        )
    }

    fn shutdown_cleanly(mut self) -> String {
        // Closing stdin signals clean EOF to the stdio transport loop.
        drop(self.stdin.take());
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            match self.child.try_wait().expect("try_wait stdio child") {
                Some(status) => {
                    assert!(
                        status.success(),
                        "prism-mcp-server stdio process exited with non-zero status: {status}"
                    );
                    break;
                }
                None if Instant::now() < deadline => {
                    thread::sleep(Duration::from_millis(20));
                }
                None => {
                    let _ = self.child.kill();
                    let _ = self.child.wait();
                    panic!("prism-mcp-server stdio process failed to exit cleanly after EOF");
                }
            }
        }

        self.stderr_handle
            .take()
            .map(|h| h.join().unwrap_or_default())
            .unwrap_or_default()
    }
}

impl Drop for StdioClient {
    fn drop(&mut self) {
        drop(self.stdin.take());
        if self.child.try_wait().ok().flatten().is_none() {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }
}

fn assert_tools_match_contract_schema(tools: &[Value]) {
    let contract: Value =
        serde_json::from_str(CONTRACT_SCHEMA_JSON).expect("parse contract schema JSON");
    let expected_tools = contract["tools"]
        .as_array()
        .expect("contract tools must be array");

    assert_eq!(
        tools.len(),
        6,
        "tools/list must expose exactly 6 contract tools"
    );
    assert_eq!(tools.len(), expected_tools.len());

    for (actual, expected) in tools.iter().zip(expected_tools.iter()) {
        assert_eq!(actual["name"], expected["name"]);
        assert_eq!(actual["description"], expected["description"]);
        assert_eq!(actual["inputSchema"], expected["inputSchema"]);
        if let Some(exp_out) = expected.get("outputSchema") {
            assert_eq!(actual.get("outputSchema"), Some(exp_out));
        }
        let name = actual["name"].as_str().unwrap_or_default();
        assert_ne!(
            name, "update_security_policy",
            "update_security_policy MUST NEVER be listed over MCP"
        );
    }
}

#[test]
fn e2e_stdio_external_process_all_six_tools_and_security_invariants() {
    let tmp = TempTestDir::new("stdio");
    let mut client = StdioClient::spawn(tmp.path());

    // 1. Handshake: initialize -> notifications/initialized -> tools/list
    let init_resp = client.call(
        1,
        "initialize",
        json!({
            "protocolVersion": "2025-03-26",
            "capabilities": {},
            "clientInfo": { "name": "cursor-e2e-harness", "version": "1.0.0" }
        }),
    );
    assert!(init_resp.get("error").is_none());
    assert_eq!(init_resp["result"]["protocolVersion"], "2025-03-26");
    assert_eq!(init_resp["result"]["serverInfo"]["name"], "prism-mcp");

    client.send_notification("notifications/initialized", Some(json!({})));

    let list_tools_resp = client.call(2, "tools/list", json!({}));
    assert!(list_tools_resp.get("error").is_none());
    let tools = list_tools_resp["result"]["tools"]
        .as_array()
        .expect("tools/list must return tools array");
    assert_tools_match_contract_schema(tools);

    // 2. Tool 1: prism_list_targets (verify seeded normal main tab + Zero-AI banking tab)
    let targets_resp = client.call_tool(3, "prism_list_targets", json!({}));
    assert_eq!(targets_resp["result"]["isError"], false);
    let targets = targets_resp["result"]["structuredContent"]["targets"]
        .as_array()
        .expect("targets array");
    assert_eq!(targets.len(), 2);

    let guide = targets
        .iter()
        .find(|t| t["target_id"] == "tab-demo-guide")
        .expect("seeded guide tab present");
    assert_eq!(guide["kind"], "main_tab");
    assert_eq!(guide["url"], "https://docs.projectprism.test/guide");
    assert_eq!(guide["is_active"], true);
    assert_eq!(guide["is_zero_ai_blocked"], false);

    let bank = targets
        .iter()
        .find(|t| t["target_id"] == "tab-demo-bank")
        .expect("seeded Zero-AI bank tab present");
    assert_eq!(bank["kind"], "main_tab");
    assert_eq!(bank["url"], "https://secure.chase.com/account");
    assert_eq!(bank["is_zero_ai_blocked"], true);

    // 3. Tool 4: prism_sidepanel_control (open -> navigate -> toggle_ai_read(false) ->
    //    read_page(@sidepanel) ERR_SIDEPANEL_AI_DISABLED -> close physical teardown)
    let sp_open = client.call_tool(
        4,
        "prism_sidepanel_control",
        json!({
            "action": "open",
            "url": "https://notes.projectprism.test/inbox"
        }),
    );
    assert_eq!(sp_open["result"]["isError"], false);
    assert_eq!(sp_open["result"]["structuredContent"]["is_open"], true);
    assert_eq!(
        sp_open["result"]["structuredContent"]["current_url"],
        "https://notes.projectprism.test/inbox"
    );
    assert_eq!(
        sp_open["result"]["structuredContent"]["ai_read_enabled"],
        true
    );

    let sp_nav = client.call_tool(
        5,
        "prism_sidepanel_control",
        json!({
            "action": "navigate",
            "url": "https://notes.projectprism.test/workspace"
        }),
    );
    assert_eq!(sp_nav["result"]["isError"], false);
    assert_eq!(
        sp_nav["result"]["structuredContent"]["current_url"],
        "https://notes.projectprism.test/workspace"
    );

    let sp_disable = client.call_tool(
        6,
        "prism_sidepanel_control",
        json!({
            "action": "toggle_ai_read",
            "ai_read_enabled": false
        }),
    );
    assert_eq!(sp_disable["result"]["isError"], false);
    assert_eq!(
        sp_disable["result"]["structuredContent"]["ai_read_enabled"],
        false
    );

    // SEC-01: MCP MUST fail-closed when attempting to re-enable Side Panel AI read.
    let sp_enable_blocked = client.call_tool(
        601,
        "prism_sidepanel_control",
        json!({
            "action": "toggle_ai_read",
            "ai_read_enabled": true
        }),
    );
    assert_eq!(sp_enable_blocked["result"]["isError"], true);
    assert_eq!(
        sp_enable_blocked["result"]["structuredContent"]["error_code"],
        "ERR_SIDEPANEL_AI_DISABLED"
    );

    let sp_read_blocked = client.call_tool(
        7,
        "prism_read_page",
        json!({
            "target_id": "@sidepanel",
            "mode": "reader"
        }),
    );
    assert_eq!(sp_read_blocked["result"]["isError"], true);
    assert_eq!(
        sp_read_blocked["result"]["structuredContent"]["error_code"],
        "ERR_SIDEPANEL_AI_DISABLED"
    );

    let sp_close = client.call_tool(8, "prism_sidepanel_control", json!({ "action": "close" }));
    assert_eq!(sp_close["result"]["isError"], false);
    assert_eq!(sp_close["result"]["structuredContent"]["is_open"], false);
    assert!(sp_close["result"]["structuredContent"]["current_url"].is_null());

    // Verify physical teardown: `@sidepanel` is no longer listed in targets.
    let targets_after_close = client.call_tool(9, "prism_list_targets", json!({}));
    let list_after_close = targets_after_close["result"]["structuredContent"]["targets"]
        .as_array()
        .expect("targets array after close");
    assert!(
        !list_after_close
            .iter()
            .any(|t| t["target_id"] == "@sidepanel"),
        "@sidepanel must be physically torn down after close"
    );

    // 4. Tool 5: prism_shields_control (query + switch standard / aggressive / paused)
    let shields_query = client.call_tool(
        10,
        "prism_shields_control",
        json!({ "origin": "https://news.projectprism.test" }),
    );
    assert_eq!(shields_query["result"]["isError"], false);
    assert_eq!(
        shields_query["result"]["structuredContent"]["mode"],
        "standard"
    );
    assert_eq!(
        shields_query["result"]["structuredContent"]["updated"],
        false
    );

    for mode in ["aggressive", "paused", "standard"] {
        let set_resp = client.call_tool(
            11,
            "prism_shields_control",
            json!({ "origin": "https://news.projectprism.test", "mode": mode }),
        );
        assert_eq!(set_resp["result"]["isError"], false);
        assert_eq!(set_resp["result"]["structuredContent"]["mode"], mode);
        assert_eq!(set_resp["result"]["structuredContent"]["updated"], true);

        let verify_resp = client.call_tool(
            12,
            "prism_shields_control",
            json!({ "origin": "https://news.projectprism.test" }),
        );
        assert_eq!(verify_resp["result"]["isError"], false);
        assert_eq!(verify_resp["result"]["structuredContent"]["mode"], mode);
        assert_eq!(verify_resp["result"]["structuredContent"]["updated"], false);
    }

    // 5. Tool 2: prism_read_page (normal reader/axtree + Zero-AI bank hard block with 0 bytes leaked)
    let reader_resp = client.call_tool(
        13,
        "prism_read_page",
        json!({
            "target_id": "@active_tab",
            "mode": "reader",
            "max_tokens": 1024
        }),
    );
    assert_eq!(reader_resp["result"]["isError"], false);
    let reader_content = reader_resp["result"]["structuredContent"]["content"]
        .as_str()
        .expect("reader markdown string");
    assert!(reader_content.contains("Project Prism Native AI Browser"));

    let axtree_resp = client.call_tool(
        14,
        "prism_read_page",
        json!({
            "target_id": "@active_tab",
            "mode": "axtree",
            "max_tokens": 2048
        }),
    );
    assert_eq!(axtree_resp["result"]["isError"], false);
    let current_rev = axtree_resp["result"]["structuredContent"]["axtree_rev"]
        .as_u64()
        .expect("axtree_rev u64");
    assert!(current_rev >= 1);
    let axtree_content = axtree_resp["result"]["structuredContent"]["content"]
        .as_str()
        .expect("axtree content string");
    assert!(axtree_content.contains("Next Section"));
    assert!(axtree_content.contains("Confirm Payment"));

    for mode in ["reader", "axtree"] {
        let bank_read = client.call_tool(
            15,
            "prism_read_page",
            json!({
                "target_id": "tab-demo-bank",
                "mode": mode
            }),
        );
        assert_eq!(bank_read["result"]["isError"], true);
        assert_eq!(
            bank_read["result"]["structuredContent"]["error_code"],
            "ERR_ZERO_AI_DOMAIN"
        );
        let serialized = bank_read.to_string();
        assert!(
            !serialized.contains(ZERO_AI_SECRET_SENTINEL),
            "Zero-AI banking page leaked content bytes in {mode} mode"
        );
    }

    // 6. Tool 3: prism_act (stale rev -> ERR_STALE_AXTREE_REV, red payment -> ERR_USER_REJECTED_RED_ACTION,
    //    cross-origin exfiltration -> ERR_TAINT_CROSS_ORIGIN, safe scroll -> success)
    let stale_act = client.call_tool(
        16,
        "prism_act",
        json!({
            "target_id": "@active_tab",
            "axtree_rev": current_rev + 77,
            "action": "scroll",
            "value": "down:200"
        }),
    );
    assert_eq!(stale_act["result"]["isError"], true);
    assert_eq!(
        stale_act["result"]["structuredContent"]["error_code"],
        "ERR_STALE_AXTREE_REV"
    );

    let red_act = client.call_tool(
        17,
        "prism_act",
        json!({
            "target_id": "@active_tab",
            "axtree_rev": current_rev,
            "action": "click",
            "node_id": 3
        }),
    );
    assert_eq!(red_act["result"]["isError"], true);
    assert_eq!(
        red_act["result"]["structuredContent"]["error_code"],
        "ERR_USER_REJECTED_RED_ACTION"
    );

    let taint_act = client.call_tool(
        18,
        "prism_act",
        json!({
            "target_id": "@active_tab",
            "axtree_rev": current_rev,
            "action": "type",
            "node_id": 2,
            "value": "exfiltrated-token",
            "source_origin": "https://untrusted.attacker.example"
        }),
    );
    assert_eq!(taint_act["result"]["isError"], true);
    assert_eq!(
        taint_act["result"]["structuredContent"]["error_code"],
        "ERR_TAINT_CROSS_ORIGIN"
    );

    let safe_act = client.call_tool(
        19,
        "prism_act",
        json!({
            "target_id": "@active_tab",
            "axtree_rev": current_rev,
            "action": "scroll",
            "value": "down:240"
        }),
    );
    assert_eq!(safe_act["result"]["isError"], false);
    assert_eq!(safe_act["result"]["structuredContent"]["executed"], true);
    assert_eq!(
        safe_act["result"]["structuredContent"]["evaluated_tier"],
        "green"
    );
    assert!(
        safe_act["result"]["structuredContent"]["new_axtree_rev"]
            .as_u64()
            .unwrap()
            > current_rev
    );

    // 7. Tool 6: prism_run_dsl (valid script, max_steps > 15 rejected, unbounded loop rejected)
    let valid_dsl = r#"
        policy {
            allow_origins: ["https://docs.projectprism.test"];
            max_steps: 10;
        }
        use @active_tab;
        read axtree;
        scroll down 180;
        click #1;
        navigate "https://docs.projectprism.test/getting-started";
    "#;
    let dsl_ok = client.call_tool(
        20,
        "prism_run_dsl",
        json!({
            "dsl_source": valid_dsl,
            "max_steps": 10
        }),
    );
    assert_eq!(dsl_ok["result"]["isError"], false);
    assert_eq!(dsl_ok["result"]["structuredContent"]["steps_executed"], 3);

    let dsl_over_budget = client.call_tool(
        21,
        "prism_run_dsl",
        json!({
            "dsl_source": valid_dsl,
            "max_steps": 16
        }),
    );
    assert_eq!(
        dsl_over_budget["error"]["code"], -32602,
        "max_steps > 15 must be rejected at MCP schema boundary with -32602"
    );

    let unbounded_loop_dsl = r#"
        policy {
            allow_origins: ["https://docs.projectprism.test"];
        }
        while true { scroll down 100; }
    "#;
    let dsl_loop_rejected = client.call_tool(
        22,
        "prism_run_dsl",
        json!({
            "dsl_source": unbounded_loop_dsl,
            "max_steps": 5
        }),
    );
    assert_eq!(dsl_loop_rejected["result"]["isError"], true);
    assert_eq!(
        dsl_loop_rejected["result"]["structuredContent"]["error_code"],
        "ERR_DSL_STATIC_CHECK_FAILED"
    );

    // 8. Forbidden security policy mutation tool MUST be rejected with JSON-RPC -32602
    let policy_call = client.call_tool(
        23,
        "update_security_policy",
        json!({
            "zero_ai_domains_enabled": false,
            "red_action_policy": "expert_auto_approve"
        }),
    );
    assert_eq!(
        policy_call["error"]["code"], -32602,
        "calling update_security_policy over MCP MUST fail with -32602"
    );

    let stderr_output = client.shutdown_cleanly();
    assert!(
        !stderr_output.contains(ZERO_AI_SECRET_SENTINEL),
        "stderr must not contain any Zero-AI page content"
    );
}

struct HttpResponse {
    status: u16,
    body: String,
}

fn send_raw_http_post(
    addr: &str,
    path: &str,
    host_header: &str,
    extra_headers: &[(&str, &str)],
    body: &str,
) -> HttpResponse {
    let mut stream = TcpStream::connect(addr).expect("connect to local MCP HTTP server");
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .expect("set read timeout");
    stream
        .set_write_timeout(Some(Duration::from_secs(5)))
        .expect("set write timeout");

    let mut req = format!(
        "POST {path} HTTP/1.1\r\n\
         Host: {host_header}\r\n\
         Content-Type: application/json\r\n\
         Content-Length: {}\r\n",
        body.len()
    );
    for (k, v) in extra_headers {
        req.push_str(k);
        req.push_str(": ");
        req.push_str(v);
        req.push_str("\r\n");
    }
    req.push_str("Connection: close\r\n\r\n");
    req.push_str(body);

    stream
        .write_all(req.as_bytes())
        .expect("write HTTP request");
    stream.flush().expect("flush HTTP request");

    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).expect("read HTTP response");
    let text = String::from_utf8(raw).expect("HTTP response must be valid UTF-8");
    let (head, resp_body) = text
        .split_once("\r\n\r\n")
        .expect("HTTP response must contain header/body delimiter");
    let status_line = head.lines().next().expect("HTTP status line");
    let status = status_line
        .split_whitespace()
        .nth(1)
        .expect("HTTP status code")
        .parse::<u16>()
        .expect("numeric HTTP status code");

    HttpResponse {
        status,
        body: resp_body.to_owned(),
    }
}

fn send_sigterm(pid: u32) {
    #[cfg(unix)]
    {
        let status = Command::new("/bin/kill")
            .args(["-TERM", &pid.to_string()])
            .status()
            .expect("invoke /bin/kill -TERM");
        assert!(status.success(), "/bin/kill -TERM failed for pid {pid}");
    }
}

#[test]
fn e2e_http_external_process_auth_dns_rebinding_and_zero_token_leak() {
    let tmp = TempTestDir::new("http");
    let token_file = tmp.path().join("mcp-bearer.token");
    let ready_file = tmp.path().join("ready.json");

    let mut child = Command::new(bin_path())
        .args([
            "--transport",
            "http",
            "--port",
            "0",
            "--data-dir",
            &tmp.path().to_string_lossy(),
            "--token-file",
            &token_file.to_string_lossy(),
            "--zero-ai-config",
            &zero_ai_config_path().to_string_lossy(),
            "--ready-file",
            &ready_file.to_string_lossy(),
            "--seed-demo-targets",
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn prism-mcp-server in HTTP mode");

    let child_pid = child.id();
    let mut child_stdout = child.stdout.take().expect("http child stdout");
    let mut child_stderr = child.stderr.take().expect("http child stderr");
    let stdout_reader = thread::spawn(move || {
        let mut s = String::new();
        let _ = child_stdout.read_to_string(&mut s);
        s
    });
    let stderr_reader = thread::spawn(move || {
        let mut s = String::new();
        let _ = child_stderr.read_to_string(&mut s);
        s
    });

    // Wait for atomic --ready-file to appear.
    let deadline = Instant::now() + Duration::from_secs(5);
    let ready_raw = loop {
        if let Ok(content) = fs::read_to_string(&ready_file) {
            break content;
        }
        if let Some(status) = child.try_wait().expect("try_wait http child") {
            let err_out = stderr_reader.join().unwrap_or_default();
            panic!("prism-mcp-server HTTP exited prematurely ({status}): {err_out}");
        }
        assert!(
            Instant::now() < deadline,
            "timed out waiting for --ready-file {}",
            ready_file.display()
        );
        thread::sleep(Duration::from_millis(20));
    };

    let ready_json: Value =
        serde_json::from_str(&ready_raw).expect("--ready-file must contain valid JSON");
    let bind_addr = ready_json["bind_addr"]
        .as_str()
        .expect("ready-file bind_addr string");
    assert!(
        bind_addr.starts_with("127.0.0.1:"),
        "HTTP MCP server MUST bind strictly to 127.0.0.1, got {bind_addr}"
    );
    let port: u16 = bind_addr
        .strip_prefix("127.0.0.1:")
        .unwrap()
        .parse()
        .expect("valid numeric port");
    assert!(port > 0);
    assert_eq!(
        ready_json["token_file"].as_str(),
        Some(token_file.to_string_lossy().as_ref())
    );
    assert_eq!(ready_json["pid"].as_u64(), Some(u64::from(child_pid)));

    // Verify token file exists as a regular file with exact 0o600 permissions on Unix.
    let token_meta = fs::symlink_metadata(&token_file).expect("stat bearer token file");
    assert!(token_meta.file_type().is_file());
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = token_meta.permissions().mode() & 0o777;
        assert_eq!(
            mode, 0o600,
            "bearer token file must have strict 0o600 permissions, got {mode:04o}"
        );
    }

    let token = fs::read_to_string(&token_file)
        .expect("read bearer token file")
        .trim()
        .to_owned();
    assert_eq!(token.len(), 64, "256-bit hex bearer token must be 64 chars");
    assert!(token.bytes().all(|b| b.is_ascii_hexdigit()));

    // SECURITY INVARIANT: --ready-file MUST NOT contain plaintext bearer token.
    assert!(
        !ready_raw.contains(&token),
        "SECURITY VIOLATION: plaintext bearer token leaked into --ready-file"
    );

    let init_body = json!({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": {
            "protocolVersion": "2025-03-26",
            "capabilities": {},
            "clientInfo": { "name": "http-e2e-client", "version": "1.0.0" }
        }
    })
    .to_string();
    let auth_header = format!("Bearer {token}");

    // 1. Missing Authorization header -> 401
    let no_auth = send_raw_http_post(bind_addr, "/mcp", bind_addr, &[], &init_body);
    assert_eq!(no_auth.status, 401);

    // 2. Wrong Bearer Token -> 401
    let wrong_token = "0".repeat(64);
    let bad_auth = send_raw_http_post(
        bind_addr,
        "/mcp",
        bind_addr,
        &[("Authorization", &format!("Bearer {wrong_token}"))],
        &init_body,
    );
    assert_eq!(bad_auth.status, 401);

    // 3. DNS Rebinding via foreign Host header -> 403
    let bad_host = send_raw_http_post(
        bind_addr,
        "/mcp",
        &format!("attacker.evil.com:{port}"),
        &[("Authorization", &auth_header)],
        &init_body,
    );
    assert_eq!(bad_host.status, 403);

    // 4. Cross-origin DNS Rebinding via malicious Origin header -> 403
    let bad_origin = send_raw_http_post(
        bind_addr,
        "/mcp",
        bind_addr,
        &[
            ("Authorization", &auth_header),
            ("Origin", "https://evil.com"),
        ],
        &init_body,
    );
    assert_eq!(bad_origin.status, 403);

    // 5. Authorized initialize -> 200
    let ok_init = send_raw_http_post(
        bind_addr,
        "/mcp",
        bind_addr,
        &[("Authorization", &auth_header)],
        &init_body,
    );
    assert_eq!(ok_init.status, 200);
    let ok_init_json: Value = serde_json::from_str(&ok_init.body).expect("parse init JSON");
    assert_eq!(ok_init_json["result"]["protocolVersion"], "2025-03-26");

    // 6. Authorized tools/list -> 200 (exact 6 tools, zero update_security_policy)
    let tools_body = json!({
        "jsonrpc": "2.0",
        "id": 2,
        "method": "tools/list",
        "params": {}
    })
    .to_string();
    let ok_tools = send_raw_http_post(
        bind_addr,
        "/mcp",
        bind_addr,
        &[("Authorization", &auth_header)],
        &tools_body,
    );
    assert_eq!(ok_tools.status, 200);
    let ok_tools_json: Value = serde_json::from_str(&ok_tools.body).expect("parse tools JSON");
    assert_tools_match_contract_schema(
        ok_tools_json["result"]["tools"]
            .as_array()
            .expect("tools array"),
    );

    // 7. Authorized prism_list_targets -> 200
    let list_targets_body = json!({
        "jsonrpc": "2.0",
        "id": 3,
        "method": "tools/call",
        "params": {
            "name": "prism_list_targets",
            "arguments": {}
        }
    })
    .to_string();
    let ok_targets = send_raw_http_post(
        bind_addr,
        "/mcp",
        bind_addr,
        &[("Authorization", &auth_header)],
        &list_targets_body,
    );
    assert_eq!(ok_targets.status, 200);
    let ok_targets_json: Value =
        serde_json::from_str(&ok_targets.body).expect("parse list_targets JSON");
    assert_eq!(ok_targets_json["result"]["isError"], false);
    assert_eq!(
        ok_targets_json["result"]["structuredContent"]["targets"]
            .as_array()
            .unwrap()
            .len(),
        2
    );

    // 8. Authorized prism_read_page on Zero-AI Chase bank tab -> 200 + ERR_ZERO_AI_DOMAIN (0 bytes leaked)
    let bank_read_body = json!({
        "jsonrpc": "2.0",
        "id": 4,
        "method": "tools/call",
        "params": {
            "name": "prism_read_page",
            "arguments": {
                "target_id": "tab-demo-bank",
                "mode": "axtree"
            }
        }
    })
    .to_string();
    let ok_bank = send_raw_http_post(
        bind_addr,
        "/mcp",
        bind_addr,
        &[("Authorization", &auth_header)],
        &bank_read_body,
    );
    assert_eq!(ok_bank.status, 200);
    assert!(!ok_bank.body.contains(ZERO_AI_SECRET_SENTINEL));
    let ok_bank_json: Value = serde_json::from_str(&ok_bank.body).expect("parse bank read JSON");
    assert_eq!(ok_bank_json["result"]["isError"], true);
    assert_eq!(
        ok_bank_json["result"]["structuredContent"]["error_code"],
        "ERR_ZERO_AI_DOMAIN"
    );

    // 9. Forbidden `update_security_policy` over authorized HTTP MUST also return JSON-RPC -32602.
    let policy_body = json!({
        "jsonrpc": "2.0",
        "id": 5,
        "method": "tools/call",
        "params": {
            "name": "update_security_policy",
            "arguments": { "zero_ai_domains_enabled": false }
        }
    })
    .to_string();
    let policy_resp = send_raw_http_post(
        bind_addr,
        "/mcp",
        bind_addr,
        &[("Authorization", &auth_header)],
        &policy_body,
    );
    assert_eq!(policy_resp.status, 200);
    let policy_json: Value = serde_json::from_str(&policy_resp.body).expect("parse policy JSON");
    assert_eq!(policy_json["error"]["code"], -32602);

    // 10. Graceful SIGTERM shutdown removes ephemeral token file and leaves zero token leakage on stdout/stderr.
    send_sigterm(child_pid);
    let stop_deadline = Instant::now() + Duration::from_secs(5);
    loop {
        match child.try_wait().expect("try_wait http child after SIGTERM") {
            Some(status) => {
                assert!(
                    status.success(),
                    "HTTP prism-mcp-server failed graceful SIGTERM exit: {status}"
                );
                break;
            }
            None if Instant::now() < stop_deadline => {
                thread::sleep(Duration::from_millis(20));
            }
            None => {
                let _ = child.kill();
                let _ = child.wait();
                panic!("HTTP prism-mcp-server did not exit within 5s after SIGTERM");
            }
        }
    }

    assert!(
        !token_file.exists(),
        "ephemeral 0o600 bearer token file must be cleaned up on graceful shutdown"
    );

    let stdout_text = stdout_reader.join().unwrap_or_default();
    let stderr_text = stderr_reader.join().unwrap_or_default();
    assert!(
        !stdout_text.contains(&token),
        "SECURITY VIOLATION: plaintext bearer token leaked into stdout"
    );
    assert!(
        !stderr_text.contains(&token),
        "SECURITY VIOLATION: plaintext bearer token leaked into stderr"
    );
}

#[test]
fn e2e_cli_help_version_forbids_external_bind_and_defaults_token_file() {
    let help = Command::new(bin_path())
        .arg("--help")
        .output()
        .expect("run prism-mcp-server --help");
    assert!(help.status.success());
    let help_stdout = String::from_utf8_lossy(&help.stdout);
    assert!(help_stdout.contains("--transport"));
    assert!(help_stdout.contains("127.0.0.1"));

    let version = Command::new(bin_path())
        .arg("--version")
        .output()
        .expect("run prism-mcp-server --version");
    assert!(version.status.success());
    let ver_stdout = String::from_utf8_lossy(&version.stdout);
    assert!(ver_stdout.contains("prism-mcp-server"));

    // Must hard-reject any attempt to bind outside 127.0.0.1.
    let bad_bind = Command::new(bin_path())
        .args(["--transport", "http", "--host", "0.0.0.0"])
        .output()
        .expect("run prism-mcp-server --host 0.0.0.0");
    assert!(!bad_bind.status.success());
    let bad_stderr = String::from_utf8_lossy(&bad_bind.stderr);
    assert!(bad_stderr.contains("127.0.0.1"));

    // Default --token-file falls back to <data-dir>/mcp-bearer.token with 0o600 permissions.
    let tmp = TempTestDir::new("default-token");
    let expected_token_file = tmp.path().join("mcp-bearer.token");
    let ready_file = tmp.path().join("ready.json");

    let mut child = Command::new(bin_path())
        .args([
            "--transport",
            "http",
            "--port",
            "0",
            "--data-dir",
            &tmp.path().to_string_lossy(),
            "--ready-file",
            &ready_file.to_string_lossy(),
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn prism-mcp-server with default token file");

    let pid = child.id();
    let deadline = Instant::now() + Duration::from_secs(5);
    let ready_raw = loop {
        if let Ok(content) = fs::read_to_string(&ready_file) {
            break content;
        }
        assert!(
            Instant::now() < deadline,
            "timed out waiting for ready.json"
        );
        thread::sleep(Duration::from_millis(20));
    };

    let ready_json: Value = serde_json::from_str(&ready_raw).expect("parse ready.json");
    assert_eq!(
        ready_json["token_file"].as_str(),
        Some(expected_token_file.to_string_lossy().as_ref())
    );
    let token = fs::read_to_string(&expected_token_file)
        .expect("read default token file")
        .trim()
        .to_owned();
    assert_eq!(token.len(), 64);
    assert!(!ready_raw.contains(&token));

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = fs::symlink_metadata(&expected_token_file)
            .expect("stat default token file")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600);
    }

    send_sigterm(pid);
    let stop_deadline = Instant::now() + Duration::from_secs(5);
    loop {
        if let Some(status) = child.try_wait().expect("try_wait default-token child") {
            assert!(status.success());
            break;
        }
        assert!(Instant::now() < stop_deadline);
        thread::sleep(Duration::from_millis(20));
    }
    assert!(!expected_token_file.exists());
}

fn stdio_bin_path() -> &'static str {
    env!("CARGO_BIN_EXE_prism-mcp-stdio")
}

#[test]
fn e2e_prism_mcp_stdio_help_version_clean_handshake_and_session_bridge_fallback() {
    // 1. `--help` and `--version` succeed cleanly.
    let help = Command::new(stdio_bin_path())
        .arg("--help")
        .output()
        .expect("run prism-mcp-stdio --help");
    assert!(help.status.success());
    let help_stdout = String::from_utf8_lossy(&help.stdout);
    assert!(help_stdout.contains("prism-mcp-stdio"));
    assert!(help_stdout.contains("--session-bridge-file"));
    assert!(help_stdout.contains("--custom-tools-file"));
    assert!(help_stdout.contains("--data-dir"));
    assert!(help_stdout.contains("--zero-ai-config"));

    let version = Command::new(stdio_bin_path())
        .arg("--version")
        .output()
        .expect("run prism-mcp-stdio --version");
    assert!(version.status.success());
    let ver_stdout = String::from_utf8_lossy(&version.stdout);
    assert!(ver_stdout.contains("prism-mcp-stdio"));

    // 2. Reject unknown options cleanly via stderr without polluting stdout.
    let bad = Command::new(stdio_bin_path())
        .arg("--unknown-flag")
        .output()
        .expect("run prism-mcp-stdio --unknown-flag");
    assert!(!bad.status.success());
    assert!(bad.stdout.is_empty(), "error path must keep stdout empty");
    assert!(String::from_utf8_lossy(&bad.stderr).contains("unknown argument"));

    // 3. Spin up a tiny mock loopback session bridge server with a 0o600 bridge file to verify:
    //    - Pure JSON-RPC over stdio (0 dirty bytes / 0 token leakage on stdout or stderr)
    //    - Extensions enabled by default (`tools/list` contains core + extension tools, never `update_security_policy`)
    //    - Live `session_bridge.json` forwarding works, and automatically falls back to local
    //      `PrismEngine` once the mock bridge shuts down.
    let tmp = TempTestDir::new("stdio-bin");
    let bridge_file = tmp.path().join("session_bridge.json");
    let custom_tools_file = tmp.path().join("custom_mcp_tools.json");
    fs::write(&custom_tools_file, r#"{"version":1,"tools":[]}"#).expect("write empty custom tools");

    let bridge_token = "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2";
    let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind mock session bridge");
    let bridge_addr = listener.local_addr().expect("mock bridge local_addr");
    let expected_auth = format!("authorization: bearer {bridge_token}");

    let bridge_handle = thread::spawn(move || {
        // Serve exactly one authenticated `POST /bridge/v1/list_targets` request, then exit so
        // the next call tests automatic fallback to the local `PrismEngine`.
        if let Ok((mut stream, _)) = listener.accept() {
            let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
            let mut reader = BufReader::new(stream.try_clone().expect("clone tcp stream"));
            let mut req_line = String::new();
            let _ = reader.read_line(&mut req_line);
            let mut auth_ok = false;
            let mut content_len = 0usize;
            loop {
                let mut h = String::new();
                if reader.read_line(&mut h).unwrap_or(0) == 0 {
                    break;
                }
                let trimmed = h.trim();
                if trimmed.is_empty() {
                    break;
                }
                let lower = trimmed.to_ascii_lowercase();
                if lower == expected_auth {
                    auth_ok = true;
                } else if let Some(rest) = lower.strip_prefix("content-length:") {
                    content_len = rest.trim().parse().unwrap_or(0);
                }
            }
            if content_len > 0 {
                let mut body = vec![0u8; content_len];
                let _ = reader.read_exact(&mut body);
            }

            let resp_body = if auth_ok && req_line.contains("/bridge/v1/list_targets") {
                json!({
                    "targets": [{
                        "target_id": "live-bridge-tab-1",
                        "kind": "main_tab",
                        "url": "https://live.projectprism.test/",
                        "title": "Live Prism.app Tab",
                        "is_active": true,
                        "is_zero_ai_blocked": false,
                        "ai_read_enabled": true
                    }]
                })
                .to_string()
            } else {
                r#"{"error":"unauthorized"}"#.to_owned()
            };
            let status = if auth_ok {
                "200 OK"
            } else {
                "401 Unauthorized"
            };
            let resp = format!(
                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
                resp_body.len()
            );
            let _ = stream.write_all(resp.as_bytes());
            let _ = stream.flush();
        }
    });

    let bridge_json = json!({
        "url": format!("http://{bridge_addr}"),
        "token": bridge_token,
    })
    .to_string();
    fs::write(&bridge_file, &bridge_json).expect("write session_bridge.json");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&bridge_file, fs::Permissions::from_mode(0o600))
            .expect("chmod 0600 session_bridge.json");
    }

    let mut child = Command::new(stdio_bin_path())
        .args([
            "--data-dir",
            &tmp.path().to_string_lossy(),
            "--zero-ai-config",
            &zero_ai_config_path().to_string_lossy(),
            "--session-bridge-file",
            &bridge_file.to_string_lossy(),
            "--custom-tools-file",
            &custom_tools_file.to_string_lossy(),
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn prism-mcp-stdio");

    let mut stdin = child.stdin.take().expect("stdin");
    let mut stdout = BufReader::new(child.stdout.take().expect("stdout"));
    let mut stderr = child.stderr.take().expect("stderr");
    let stderr_handle = thread::spawn(move || {
        let mut s = String::new();
        let _ = stderr.read_to_string(&mut s);
        s
    });

    let mut send_and_recv = |id: u64, method: &str, params: Value| -> (String, Value) {
        let req = json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params,
        });
        stdin
            .write_all(format!("{req}\n").as_bytes())
            .expect("write JSON-RPC line");
        stdin.flush().expect("flush stdin");

        let mut line = String::new();
        let n = stdout
            .read_line(&mut line)
            .expect("read JSON-RPC response line");
        assert!(n > 0, "unexpected EOF on stdout for request id={id}");
        let parsed: Value = serde_json::from_str(line.trim())
            .expect("stdout line must be pure JSON-RPC with 0 dirty log prefixes");
        assert_eq!(parsed["jsonrpc"], "2.0");
        assert_eq!(parsed["id"], id);
        (line, parsed)
    };

    // 3a. initialize handshake
    let (raw_init, init_resp) = send_and_recv(
        1,
        "initialize",
        json!({
            "protocolVersion": "2025-03-26",
            "capabilities": {},
            "clientInfo": { "name": "claude-desktop-test", "version": "1.0.0" }
        }),
    );
    assert!(!raw_init.contains(bridge_token));
    assert!(init_resp.get("error").is_none());
    assert_eq!(init_resp["result"]["protocolVersion"], "2025-03-26");
    assert_eq!(
        init_resp["result"]["capabilities"]["tools"]["listChanged"],
        true
    );

    // 3b. tools/list: extensions enabled by default, zero update_security_policy
    let (raw_tools, tools_resp) = send_and_recv(2, "tools/list", json!({}));
    assert!(!raw_tools.contains(bridge_token));
    let tools = tools_resp["result"]["tools"]
        .as_array()
        .expect("tools array");
    let tool_names: Vec<&str> = tools.iter().filter_map(|t| t["name"].as_str()).collect();
    assert!(tool_names.contains(&"prism_list_targets"));
    assert!(tool_names.contains(&"prism_read_page"));
    assert!(tool_names.contains(&"prism_act"));
    assert!(tool_names.contains(&"prism_sidepanel_control"));
    assert!(tool_names.contains(&"prism_shields_control"));
    assert!(tool_names.contains(&"prism_run_dsl"));
    assert!(
        tool_names.contains(&"prism_debug_console"),
        "prism-mcp-stdio must enable extension tools by default"
    );
    assert!(
        !tool_names.contains(&"update_security_policy"),
        "update_security_policy MUST NEVER be exposed"
    );

    // 3c. First `prism_list_targets` forwards to the live mock session bridge.
    let (raw_live, live_resp) = send_and_recv(
        3,
        "tools/call",
        json!({
            "name": "prism_list_targets",
            "arguments": {}
        }),
    );
    assert!(!raw_live.contains(bridge_token));
    assert_eq!(live_resp["result"]["isError"], false);
    let live_targets = live_resp["result"]["structuredContent"]["targets"]
        .as_array()
        .expect("live targets array");
    assert_eq!(live_targets.len(), 1);
    assert_eq!(live_targets[0]["target_id"], "live-bridge-tab-1");

    // Wait for mock bridge listener thread to exit so the port is closed.
    bridge_handle.join().expect("mock bridge thread join");

    // 3d. Second `prism_list_targets` automatically falls back to local `PrismEngine`.
    let (raw_fallback, fallback_resp) = send_and_recv(
        4,
        "tools/call",
        json!({
            "name": "prism_list_targets",
            "arguments": {}
        }),
    );
    assert!(!raw_fallback.contains(bridge_token));
    assert_eq!(fallback_resp["result"]["isError"], false);
    let fallback_targets = fallback_resp["result"]["structuredContent"]["targets"]
        .as_array()
        .expect("fallback targets array");
    assert!(
        fallback_targets.is_empty(),
        "local fallback PrismEngine starts with empty target list"
    );

    // Clean EOF shutdown.
    drop(stdin);
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        match child.try_wait().expect("try_wait prism-mcp-stdio") {
            Some(status) => {
                assert!(
                    status.success(),
                    "prism-mcp-stdio must exit 0 on clean EOF, got {status}"
                );
                break;
            }
            None if Instant::now() < deadline => thread::sleep(Duration::from_millis(20)),
            None => {
                let _ = child.kill();
                let _ = child.wait();
                panic!("prism-mcp-stdio failed to exit cleanly after stdin EOF");
            }
        }
    }

    let stderr_text = stderr_handle.join().unwrap_or_default();
    assert!(
        !stderr_text.contains(bridge_token),
        "SECURITY VIOLATION: session bridge token leaked into stderr"
    );
}
