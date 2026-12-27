# Project Prism for macOS — Antigravity Agent Engineering Rules (`AGENTS.md`)

> **Read `docs/PRD-macOS.md` and `contracts/*` before writing any code.**  
> This repository follows a **Contract-Driven Monorepo** workflow led by a solo Chief Architect with multi-agent implementation.

## 1. Non-Negotiable Architecture Locks
1. **NO Electron / Web-Wrapper UI**: Never introduce Electron, Tauri WebView UI, Flutter, or React Native. The macOS browser chrome MUST be pure native **Swift 6 + AppKit** (SwiftUI permitted only for Settings and Popovers), embedding **CEF (Chromium Embedded Framework)** via `macos/CefBridge/` and calling **Rust (`prism-core`)** via **Mozilla UniFFI (`PrismCore.xcframework`)**.
2. **NO Chromium Core Refactoring**: Do not fork or refactor Chromium internals. Use prebuilt CEF binaries and keep C++ bridge code minimal and isolated inside `macos/CefBridge/`.
3. **macOS-Only Scope (v1.0)**: Do NOT scaffold Windows (`GPUI`/`WinUI`), iOS (`WKWebView`), Android (`GeckoView`), E2EE Cloud Sync, or Widevine DRM in this repository until explicitly instructed.

## 2. Contract Immutability (`contracts/`)
- Files under `contracts/` (`prism_core.udl`, `prism-mcp.schema.json`, `browser_action_dsl.ebnf`, `zero_ai_domains.toml`) are the **Single Source of Truth**.
- Coding agents MUST treat `contracts/` as **read-only**. If an implementation requires a contract change, pause and propose the exact diff to the Chief Architect for approval first.

## 3. Two-Tier Security Model (Safe-by-Default + Security Expert Mode)
### 3.1 User-Configurable Security Policies (Enabled by Default, Toggleable in macOS Settings)
Users (e.g., security teams, penetration testers, QA engineers) MAY relax the following policies via native macOS `Settings -> Security & Expert Mode`:
1. **Zero-AI Domain Policy**: Editable allowlist/blocklist, per-domain temporary bypass, or full disable in Expert Mode (default: enabled using `contracts/security/zero_ai_domains.toml`).
2. **Red-Tier Confirmation Policy**: Switchable between `Strict` (default: all red actions require native `NSPanel`), `CriticalOnly` (payments/account deletion only), or `ExpertAutoApprove` (auto-approve for authorized security testing/automation).
3. **Cross-Origin / Cross-Pane Taint Tracking**: Independently toggleable (default: enabled).
4. **Agent Step Budget**: Default `15` steps; configurable up to `100` in Expert Mode.

### 3.2 Non-Negotiable Core Invariants (Cannot Be Disabled Even in Expert Mode)
1. **Human UI-Only Policy Control**: `update_security_policy` is exposed ONLY to native Swift/AppKit Settings via UniFFI. **NEVER** expose any MCP Tool, DSL statement, or webpage API capable of weakening or toggling security policies.
2. **High-Friction Unlock + Visual Indicator + Auto-Revert**: Relaxing any guard MUST require macOS **Touch ID / system password (`LocalAuthentication`)**, display a persistent `GUARD RELAXED` badge next to the address bar, and default to auto-reverting to safe defaults after `30 minutes` or window close (user may explicitly opt into persistent session).
3. **Hardware Takeover & Audit Trail**: Pressing `Esc` MUST abort any active agent loop within `100ms`, and every Expert Mode auto-approved action MUST be written to the local append-only Audit Log.
4. **macOS Keychain Only**: Never store API keys, OpenRouter OAuth tokens, or MCP bearer tokens in plaintext JSON/SQLite; use `Security.framework` Keychain on macOS (and `0600` ephemeral token files for local MCP discovery).

## 4. Verification Gates (Required Before Marking Any Task Done)
- **Rust (`crates/`)**:
  - `cargo test --workspace` MUST pass with 0 failures.
  - `cargo clippy --workspace --all-targets -- -D warnings` MUST pass with 0 warnings.
  - `cargo fmt --all -- --check` MUST pass.
- **macOS (`macos/`, Sprint 2+)**:
  - `xcodebuild` / `swift build` on `arm64` MUST succeed with 0 errors.

## 5. Incremental Sprint Execution Order
Do **not** implement multiple sprints in one pass. Complete and verify in order:
- **Sprint 1 (Current Target — Pure Rust Core + Chrome CDP Harness)**:
  1. `prism-guard` (Green/Yellow/Red classifier, Zero-AI matcher, Taint Tracking)
  2. `prism-shields` (`adblock-rust` engine, cosmetic CSS, YouTube 4x live-stream guard)
  3. `prism-distiller` (Semantic Reader Markdown + Viewport AXTree + Delta Diffing)
  4. `prism-router` (OpenRouter `:free` 100ms circuit-breaker failover, BYOK, ZDR gate)
  5. `prism-dsl` (EBNF parser, AST static safety verifier, bounded sandbox interpreter)
  6. `prism-mcp` (Local `stdio` + `127.0.0.1` Streamable HTTP MCP Server for the 6 tools)
  7. `prism-core` (State machine, SQLite persistence, UniFFI bindings) + `tests/cdp-harness/` connecting to local Chrome `--remote-debugging-port=9222`
- **Sprint 2**: macOS minimal native browser shell (`Swift/AppKit` + `CefBridge` + `PrismCore.xcframework` + `Prism Shields` network hook + Keychain).
- **Sprint 3**: Native toggleable 44px Side Panel Rail (independent CEF `WebContents`, Dual-Target CDP `@sidepanel`), AI Reader & Live Action cursor overlay, AppKit Red-Action `NSPanel`, memory-pressure tab hibernation.
- **Sprint 4**: Local `prism-mcp` end-to-end with Cursor / Claude Desktop / Gemini CLI, Chrome/Safari/Arc bookmark import, Hardened Runtime signing, Apple Notarization, `.dmg` packaging.
