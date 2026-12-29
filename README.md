# Project Prism for macOS

**Zero-subscription-lock-in, native AI browser for macOS 14+ (Apple Silicon `arm64`).**

Project Prism pairs a **pure-Rust core (`prism-core`)** with a **native Swift 6 / AppKit browser shell** and a **thin Objective-C++ CEF 156/158+ (Chromium Embedded Framework) bridge** connected via **Mozilla UniFFI (`PrismCore.xcframework`)**. It delivers native 120Hz ProMotion responsiveness, H.264/AAC/HEVC MP4 playback (with `--proprietary-codecs`), Brave-grade ad & tracker blocking, full Chrome Web Store MV3 extensions, an integrated **Ora AI** sidebar, live DOM automation over CDP/MCP, multi-tab AI orchestration, embedded Chromium DevTools, and both **Local & Remote MCP (Model Context Protocol)** control—with **zero Electron or WebView UI wrappers**.

---

## Key Capabilities

### Native macOS Browser Shell (Swift 6 + AppKit + CEF 156/158+)
- **Zero Electron / WebView Chrome**: Pure native AppKit windowing, Brave-style tab strip with full right-click tab context menu (insert tab to right, color-coded tab groups, move to new window, open in Incognito/profile container, CEF split view, reload, duplicate, pin/unpin, per-tab & per-site CEF `SetAudioMuted`, reading list, native share, close duplicates/others/right, reopen closed tab, bookmark all tabs, and native **Vertical Tabs Sidebar**), unified toolbar (with automatic omnibox focus release, live URL sync, and dynamic traffic-light inset for Vertical Tabs), overflow menu, bookmarks bar (with O(1) version-checked rebuild skipping, coalesced background persistence, folder popovers, drag-and-drop reordering, cross-origin favicon pollution guards, and native hover tooltips), find bar, page context menus, and synchronized Chromium locale (`--lang`, `CefSettings.locale`, `intl.selected_languages`, `intl.accept_languages`, and HTTP `Accept-Language`) matching the user's browser language preference.
- **High-Efficiency Native Main Thread**: On-demand CEF external message pump with low-frequency `NSDefaultRunLoopMode` safety net (zero 62.5Hz idle spin during scrolling/menu tracking), coalesced background `0600` bookmark/history persistence, deduplicated page-hook injection, and off-main-thread local browsing memory indexing.
- **MP4 / H.264 / AAC / HEVC Media Playback**: Optional pinned CEF 158 (`--proprietary-codecs`) build with SHA-256 verification for full HTML5 MP4 video and audio playback alongside standard open-codec CEF 156.
- **Full Chrome Extensions (MV2 & MV3)**:
  - Direct installation from the **Chrome Web Store** (streaming CRX2/CRX3 download with Zip-Slip & symlink validation, deterministic CRX public-key extraction, and live store button/banner status sync without reloading).
  - Unpacked developer extension loading, toolbar pinning, and native `.floating`-level extension popups supporting both `action.default_popup` (e.g., Bitwarden Password Manager with inline autofill) and MV3 `side_panel.default_path`.
- **Embedded Chromium DevTools & Device Emulation**: Native docked/undocked DevTools (`Inspect Element`, `Console`, `Network`, `View Source`) plus responsive device toolbar presets.
- **Multi-Profile & Browser Migration**: Native user profiles (with isolated preferences and Guest window support) and 30-second bookmark/history import from **Brave, Chrome, Safari, and Arc** (strictly excluding cookies and passwords).
- **Brave-Grade Prism Shields**: Sub-`0.1ms` synchronous `OnBeforeResourceLoad` filtering powered by Rust `adblock-rust`, tracking parameter stripping, cosmetic CSS injection, YouTube 4x livestream protection, per-origin shield modes, and Standard-mode compatibility for legitimate site analytics/error-monitoring scripts (e.g., Matomo, Sentry, Bugsnag, New Relic moved to Aggressive mode).
- **Memory-Pressure Tab Hibernation**: Automatic idle/memory-pressure tab unloading with scrubbed snapshot restoration (recursive secret redaction) and instant wake.

### Resident AI, Side Panel & Multi-AI Orchestration
- **Toggleable 44px Native Side Panel Rail**: Independent CEF `WebContents` (`@sidepanel`) with collapse/expand state preservation, physical teardown on close, and dual-fullscreen auto-hide.
- **Ora AI Native Sidebar**: Built-in AI assistant supporting OpenRouter `:free` automatic `100ms` circuit-breaker failover, multi-provider BYOK (OpenRouter, OpenAI, Anthropic, Gemini, custom OpenAI-compatible endpoints), Zero-Data-Retention (ZDR) gating, cross-tab AI Reader with `[Source N]` citations, and local privacy-filtered browsing memory.
- **Watch-Me-Once Workflow Recorder & Docked Multi-AI Tab Relay**: Record real browser interactions into bounded `prism-dsl` workflows, expose them as Web-to-MCP tools, or orchestrate live Ping-Pong / Round-Robin / Moderator conversations directly from the dedicated **44px Side Panel Rail Relay slot** across open web AI tabs (ChatGPT, Gemini, Claude, DeepSeek, Muse, or custom recorded sites) using Shadow-DOM-aware live CDP composer/send/streaming adapters, generic main-conversation fallback extraction, stale-streaming convergence guards, prompt-injection boundaries, and an instant Kill Switch.
- **Native Ora AI & Side Panel Web-LLM MCP Browser Control**: Whenever Local MCP or Remote MCP is running, **Ora AI** automatically connects over loopback (`127.0.0.1`) with ephemeral in-memory bearer auth to control browser tabs directly via MCP. In addition, the **Side Panel Web-LLM ⇄ MCP Bridge** lets *any* web-based LLM opened inside `@sidepanel` (including Gemini, DeepSeek, Muse, ChatGPT, or Claude) execute Prism MCP browser tools through native Swift (zero bearer token or security-policy exposure to webpage JS, strict origin-lock, bounded step budget, and `<100ms` `Esc` stop).

### Local & Remote MCP Server (16 Tools + Cloudflare Workers Fixed-URL Relay)
- **6 Contract-Defined Core Tools** (`contracts/mcp/prism-mcp.schema.json`): `prism_list_targets`, `prism_read_page` (async live CDP `Accessibility.getFullAXTree` + sparse-SPA DOM outline + structured Reader Markdown), `prism_act` (live DOM element resolution via `backendDOMNodeId` / non-invasive `window.__prismNodeMap` for accurate `click` coordinates, `type` input focus, `<select>` option selection with `input`/`change` events, and real CDP `Input.dispatchKeyEvent`), `prism_sidepanel_control`, `prism_shields_control`, and `prism_run_dsl`.
- **10 Extended Automation & Coding Tools**: Live tab creation (`prism_open_tab`), console & network debugging (`prism_debug_console`, `prism_debug_network`, `prism_read_console_and_errors`), viewport screenshots (`prism_capture_screenshot`, `prism_screenshot_viewport`), DOM waiting & live SSE subscriptions (`prism_wait_for`, `prism_subscribe_dom`), and Multi-AI Relay monitoring/stopping (`prism_relay_status`, `prism_relay_stop`).
- **Local Transports**: `stdio` (`prism-mcp-stdio` / `prism-mcp-server --transport stdio`) and loopback-only `127.0.0.1` Streamable HTTP with `0600` ephemeral bearer tokens and DNS rebinding protection—ready out-of-the-box for Cursor, Claude Desktop, and Gemini CLI.
- **Remote HTTPS MCP Gateway (OAuth 2.1 + PKCE)**: Connect cloud AI clients (e.g., ChatGPT Developer Mode, Claude Web Connectors, Gemini Connectors) securely back to your local Prism session via **OAuth 2.1 (`S256` PKCE)**, native AppKit consent `NSPanel`, per-scope enforcement (`prism:read`, `prism:act`, `prism:debug`), toolbar one-click Kill Switch, and a zero-cost **Cloudflare Workers + SQLite Durable Objects** persistent relay (`relay/cloudflare-worker/`) giving every Prism installation a stable HTTPS endpoint without manual tunneling.

---

## Architecture & Security Model

### Contract-Driven Monorepo Layout

```text
resident-ai-browser/
├── contracts/                         # Single Source of Truth (immutable read-only)
│   ├── uniffi/prism_core.udl          # Rust <-> Swift UniFFI interface contract
│   ├── mcp/prism-mcp.schema.json      # Core 6 MCP Tools JSON Schema & error codes
│   ├── dsl/browser_action_dsl.ebnf    # Bounded Browser Action DSL grammar
│   └── security/zero_ai_domains.toml  # Default Zero-AI sensitive domains & red rules
├── crates/                            # Pure Rust core workspace (7 crates)
│   ├── prism-guard/                   # Green/Yellow/Red classifier, Zero-AI, Taint Tracking, Audit Log
│   ├── prism-shields/                 # adblock-rust engine, cosmetic CSS, YouTube 4x livestream guard
│   ├── prism-distiller/               # Semantic Reader Markdown + Viewport AXTree + Delta Diffing
│   ├── prism-router/                  # OpenRouter :free 100ms failover, BYOK, ZDR hard gate
│   ├── prism-dsl/                     # EBNF parser, AST static safety verifier, bounded interpreter
│   ├── prism-mcp/                     # Local stdio + 127.0.0.1 Streamable HTTP + OAuth 2.1 + SSE MCP server
│   └── prism-core/                    # State machine, SQLite, local browsing memory, UniFFI exports & bins
├── macos/                             # Native Swift 6 / AppKit shell + thin ObjC++ CEF 156/158+ bridge
│   ├── Package.swift                  # SwiftPM manifest (macOS 14+, Swift 6)
│   ├── CefBridge/                     # Minimal CEF bridge, Shields hook, Extensions, DevTools, Dual-Target CDP
│   ├── Sources/                       # PrismApp, PrismAppCore, PrismCoreService, PrismSecurity, UniFFI bindings
│   ├── Packaging/                     # AppIcon, Hardened Runtime entitlements & Sparkle 2 appcast.xml
│   ├── scripts/                       # build-xcframework.sh, download-cef.sh, bundle-app.sh, sign-and-notarize.sh
│   └── Tests/                         # Swift Testing suites (51 suites / 398 tests)
├── relay/
│   └── cloudflare-worker/             # Cloudflare Worker + SQLite Durable Object WebSocket relay for Remote MCP
├── docs/                              # Technical specifications (Remote MCP Gateway & Multi-AI Relay)
├── scripts/                           # Contract checksum & security gate scripts
└── tests/
    ├── cdp-harness/                   # Chrome CDP integration harness (--remote-debugging-port=9222)
    └── perf-bench/                    # Performance benchmarks (Shields < 0.1ms, AXTree reduction, Esc < 100ms)
```

### Non-Negotiable Architecture Locks
- **No Electron / WebView UI**: Browser chrome is pure native Swift 6 + AppKit (SwiftUI used only for Settings and Popovers).
- **No Chromium Core Fork**: Uses prebuilt CEF binaries strictly isolated inside `macos/CefBridge/`.
- **Contracts as Single Source of Truth**: `contracts/` is immutable during implementation and verified via `scripts/contracts.sha256`.

### Two-Tier Security Model (Safe-by-Default + Security Expert Mode)

| Layer | Behavior |
| :--- | :--- |
| **Safe-by-Default Policies** (configurable in native `Settings -> Security & Expert Mode`) | Zero-AI sensitive domain blocking (`zero_ai_domains.toml`), Red-Tier Confirmation (`Strict` / `CriticalOnly` / `ExpertAutoApprove`), Cross-Origin & Cross-Pane Taint Tracking, and Agent Step Budget (default `15`, configurable up to `100` in Expert Mode). For authorized security testing, explicitly disabling **both** Global Zero-AI and Ora AI Zero-AI via Touch ID suspends relaxable guards (including remote MCP prompts) while logging every auto-approved action to the local append-only Audit Log; **re-enabling either Zero-AI switch, closing the window, or timer expiry immediately restores all security defenses**. |
| **Non-Negotiable Core Invariants** (cannot be disabled) | 1. **Human UI-Only Policy Control**: `update_security_policy` is exposed exclusively to native AppKit Settings via UniFFI—**never** via MCP Tools, DSL, or web APIs.<br>2. **Touch ID / Password Unlock + Auto-Revert**: Relaxing guards requires macOS `LocalAuthentication`, displays a persistent `GUARD RELAXED` badge, and auto-reverts after 30 minutes or window close.<br>3. **Hardware Takeover & Audit Trail**: Pressing `Esc` aborts any active agent loop within `100ms`; every Expert auto-approved action is recorded in the local append-only Audit Log.<br>4. **macOS Keychain Only**: API keys, OpenRouter OAuth tokens, and local MCP bearer tokens are stored in `Security.framework` Keychain (plus `0600` `O_NOFOLLOW` ephemeral token files for local MCP discovery). |

---

## Local Build & Verification

### Prerequisites
- macOS 14 Sonoma+ on Apple Silicon (`arm64`)
- Rust toolchain `1.80+` (`rustup`, `cargo`, `clippy`, `rustfmt`)
- Xcode 16+ **or** Xcode Command Line Tools (`swift` 6.0+)

### 1. Rust Core Verification Gates

```bash
cargo test --workspace
cargo test -p perf-bench --release
cargo clippy --workspace --all-targets -- -D warnings
cargo fmt --all -- --check
```

### 2. Build `PrismCore.xcframework` & UniFFI Swift Bindings

```bash
./macos/scripts/build-xcframework.sh --release
# Or for faster local iteration:
./macos/scripts/build-xcframework.sh --debug
```

### 3. Download Prebuilt CEF (With Optional H.264 / AAC / HEVC MP4 Support)

```bash
# Inspect pinned CEF macOS arm64 release and SHA-256 without downloading:
./macos/scripts/download-cef.sh --dry-run

# Download, verify SHA-256, and extract standard open-codec CEF to macos/ThirdParty/CEF:
./macos/scripts/download-cef.sh

# Or download the pinned CEF 158 macOS arm64 build with H.264 / AAC / HEVC MP4 playback enabled:
./macos/scripts/download-cef.sh --proprietary-codecs
./macos/scripts/build-cef-wrapper.sh --force
```

### 4. Build & Test macOS Native Targets (`arm64`)

```bash
swift build --package-path macos
```

On **CommandLineTools-only** macOS environments (without full `Xcode.app`), pass `-Xswiftc -F` so SwiftPM locates Command Line Tools' `Testing.framework`:

```bash
cd macos && swift test \
  --enable-swift-testing --disable-xctest --no-parallel \
  -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks
```

---

## Local & Remote `prism-mcp-server` Setup

### Build & Run Standalone

```bash
# Build the standalone MCP server binaries
cargo build --release -p prism-core --bin prism-mcp-server --bin prism-mcp-stdio

# Inspect CLI options
./target/release/prism-mcp-server --help

# Run in stdio mode (for Cursor, Claude Desktop, Gemini CLI)
./target/release/prism-mcp-server --transport stdio

# Run in loopback Streamable HTTP mode (127.0.0.1 only, 0600 bearer token file)
./target/release/prism-mcp-server \
  --transport http \
  --port 0 \
  --data-dir "$HOME/Library/Application Support/ProjectPrism/mcp" \
  --token-file "$HOME/Library/Application Support/ProjectPrism/mcp/mcp-bearer.token" \
  --ready-file "$HOME/Library/Application Support/ProjectPrism/mcp/mcp-ready.json"
```

When assembled with `bundle-app.sh`, both `prism-mcp-server` and `prism-mcp-stdio` are embedded inside `Prism.app/Contents/MacOS/` and managed automatically via native `Settings -> Local MCP`.

### Local Client Configuration Examples (`stdio`, Recommended)

Replace `/Applications/Prism.app/Contents/MacOS/prism-mcp-server` with your local `./target/release/prism-mcp-server` path if running from source.

#### Cursor (`~/.cursor/mcp.json`)

```json
{
  "mcpServers": {
    "project-prism": {
      "command": "/Applications/Prism.app/Contents/MacOS/prism-mcp-server",
      "args": ["--transport", "stdio"]
    }
  }
}
```

#### Claude Desktop (`~/Library/Application Support/Claude/claude_desktop_config.json`)

```json
{
  "mcpServers": {
    "project-prism": {
      "command": "/Applications/Prism.app/Contents/MacOS/prism-mcp-server",
      "args": ["--transport", "stdio"]
    }
  }
}
```

#### Gemini CLI (`~/.gemini/settings.json`)

```json
{
  "mcpServers": {
    "project-prism": {
      "command": "/Applications/Prism.app/Contents/MacOS/prism-mcp-server",
      "args": ["--transport", "stdio"]
    }
  }
}
```

### Self-Hosting the Remote MCP Relay (`relay/cloudflare-worker/`)

Project Prism ships a lightweight Cloudflare Worker + SQLite Durable Object relay so users can connect cloud AI clients (ChatGPT, Claude Web, Gemini) over a persistent HTTPS URL with OAuth 2.1 PKCE without keeping a manual tunnel process running:

```bash
cd relay/cloudflare-worker
npm install
npx cf deploy
```

> **Security Rule**: Never hardcode plaintext bearer tokens inside client JSON configs. Local HTTP tokens are written to `0600` ephemeral files (`O_NOFOLLOW`), and `prism-mcp-server` strictly enforces `401` for invalid tokens, `403` against DNS rebinding (`Host` / `Origin` validation), and native macOS `NSPanel` consent before issuing any remote OAuth 2.1 access token.

---

## Hardened Runtime Signing, Notarization & `.dmg` Packaging

### Entitlements Layout (`macos/Packaging/`)
- `macos/Packaging/Prism.entitlements`: Minimal entitlements for `Prism.app` and embedded MCP binaries (`network.client` + loopback `network.server` only; never enables `disable-library-validation`, `allow-jit`, or `allow-unsigned-executable-memory`).
- `macos/Packaging/PrismHelper.entitlements`: Minimal CEF Helper entitlements (`allow-jit`, `allow-unsigned-executable-memory`, `network.client`) applied exclusively to `Prism Helper (Renderer|GPU|Plugin).app`.
- `macos/Packaging/appcast.xml`: Sparkle 2 macOS `arm64` Appcast feed (`sparkle:minimumSystemVersion = 14.0`, HTTPS enclosure URL, `sparkle:edSignature`).

### 1. Local Ad-Hoc Signing & Verified `.dmg` Packaging

No Apple Developer ID certificate is required to assemble, sign inside-out, and verify the bundle and `.dmg` locally:

```bash
./macos/scripts/bundle-app.sh --release --quit-running
./macos/scripts/sign-and-notarize.sh --adhoc --skip-notarize
codesign --verify --deep --strict --verbose=2 macos/build/Prism.app
hdiutil verify macos/build/ProjectPrism-macOS-arm64.dmg
```

> **Note**: `bundle-app.sh` refuses to overwrite a currently running `Prism.app` in-place unless `--quit-running` is passed, preventing CEF browser/helper process version mismatches.

Outputs:
- Signed app bundle: `macos/build/Prism.app` (with embedded `prism-mcp-server`, `prism-mcp-stdio`, `zero_ai_domains.toml`, and CEF framework + 3 Helper bundles)
- Verified disk image: `macos/build/ProjectPrism-macOS-arm64.dmg`

### 2. Production Release (Developer ID + Apple Notarization + Sparkle 2)

1. Store your Apple Notarization credentials once in macOS Keychain:
   ```bash
   xcrun notarytool store-credentials "prism-notary" \
     --apple-id "you@example.com" \
     --team-id "YOURTEAMID" \
     --password "app-specific-password"
   ```
2. Build `PrismCore.xcframework`, ensure `macos/ThirdParty/CEF` is present, and assemble the release bundle:
   ```bash
   ./macos/scripts/build-xcframework.sh --release
   ./macos/scripts/bundle-app.sh \
     --release \
     --version 1.0.0-alpha.1 \
     --build-number 100
   ```
3. Perform inside-out Developer ID Hardened Runtime signing (`--timestamp --options runtime`), `.dmg` packaging, online Apple Notarization, stapling, and `spctl --assess`:
   ```bash
   ./macos/scripts/sign-and-notarize.sh \
     --identity "Developer ID Application: Your Organization (YOURTEAMID)" \
     --notary-profile "prism-notary"
   ```
4. Sign the notarized `.dmg` for Sparkle 2 with `sign_update` and update `sparkle:edSignature` and `length` in `macos/Packaging/appcast.xml` before publishing.

---

## License

Dual-licensed under MIT or Apache-2.0 (`Cargo.toml`).
