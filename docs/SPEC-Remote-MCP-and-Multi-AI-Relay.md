# Project Prism Technical Specification: Remote MCP Gateway & Multi-AI Tab Relay

- **Version**: v1.0
- **Date**: 2026-12-28
- **Project**: Project Prism for macOS (`resident-ai-browser`)
- **Audience**: Core Rust & macOS Swift Engineers
- **Foundational Components**:
  - `macos/Sources/PrismAppCore/Mcp/AuthenticatedSessionBridgeServer.swift` (live-tab authenticated action bridge)
  - `macos/Sources/PrismAppCore/Mcp/LocalMcpServerController.swift` (local `prism-mcp-server` lifecycle & `0600` token isolation)
  - `macos/Sources/PrismAppCore/Mcp/McpClientConfigGenerator.swift` (local & remote MCP client config generator)
  - `crates/prism-mcp/src/http.rs`, `session_bridge.rs`, `extensions.rs`, `subscriptions.rs` (Rust Streamable HTTP + SSE DOM subscriptions)
  - `macos/Sources/PrismAppCore/Workflows/ActionRecorderEngine.swift`, `WebToMcpToolRegistry.swift` (Watch-Me-Once recorder & `prism-dsl` custom tools)

---

## 0. Global Security Invariants (Mandatory Across Both Features)

1. **Loopback Core Never Downgraded**: `prism-mcp-server` always binds strictly to `127.0.0.1:<port>`, never `0.0.0.0` or unencrypted LAN interfaces.
2. **Zero-AI Sensitive Domain Hard Block**: All remote MCP calls and cross-tab relays must pass `OraAIZeroAIDomainGuard` / Rust `zero_ai` checks; reading or acting on banking, government, auth, password manager, corporate intranet, or Incognito tabs is strictly forbidden.
3. **Unforgeable Red-Tier Confirmation**: High-risk write actions (form submission, transactions, deletion, remote OAuth approval) require explicit approval via native AppKit `NSPanel`. No MCP tool may ever weaken security policies or disable Zero-AI guards.
4. **Credential Isolation**: Secret files are written atomically using `O_NOFOLLOW` + `0600` permissions; in-memory secrets are wrapped in `RedactedSecretValue` and never logged.
5. **Swift 6 Strict Concurrency & Zero Zombie Subprocesses**: All child processes (including optional `cloudflared`) must be deterministically terminated on `deinit` and app exit via an RAII lifecycle box.

---

## 1. Feature A: Multi-AI Tab Relay (Cross-Tab Web AI Orchestrator)

### 1.1 Goal
Allow users with multiple web-based AI sessions open in Project Prism (**Gemini, ChatGPT, DeepSeek, Claude, Muse**, or any custom web chat interface) to run automated multi-round discussions, peer reviews, debates, or handoffs **without requiring API keys or vendor MCP support**.

### 1.2 Core Modules

| Module Path | Responsibility |
| :--- | :--- |
| `macos/Sources/PrismAppCore/Workflows/MultiAiRelayModels.swift` | `Sendable` / `Codable` models for participants, relay modes, guardrails, state machine, and transcripts |
| `macos/Sources/PrismAppCore/Workflows/WebAiAdapterRegistry.swift` | Built-in selectors and stream-completion adapters for Gemini, ChatGPT, DeepSeek, Claude, and Muse, plus zero-code recorded fallback via `WebToMcpToolRegistry` |
| `macos/Sources/PrismAppCore/Workflows/MultiAiRelayEngine.swift` | `@MainActor` orchestration state machine managing turn routing, timeouts, prompt-injection fencing, and instant cancellation |
| `macos/Sources/PrismAppCore/Workflows/MultiAiRelayPanelView.swift` | Native SwiftUI panel mounted in the Side Panel Rail (tab selection, mode config, live transcript, per-turn approval, Markdown export) |
| `crates/prism-mcp/src/extensions.rs` | Exposes `prism_relay_status` and `prism_relay_stop` so MCP clients can monitor or halt active relays |

### 1.3 Core Data Models (`MultiAiRelayModels.swift`)

```swift
public enum WebAiProviderKind: String, CaseIterable, Codable, Sendable {
    case geminiWeb
    case chatgptWeb
    case deepseekWeb
    case claudeWeb
    case museWeb
    case customRecorded
}

public enum MultiAiRelayMode: String, CaseIterable, Codable, Sendable {
    case pingPong       // A <-> B two-party debate / critique
    case roundRobin     // A -> B -> C -> ... sequential roundtable
    case moderatorPanel // Ora AI or designated tab synthesizes and dispatches
}

public struct MultiAiRelayGuardrails: Codable, Sendable, Equatable {
    public var maxRounds: Int = 5                    // Default 5, hard cap 20
    public var perTurnTimeoutSeconds: Int = 90       // Hard cap 300s
    public var domStabilityWindowMs: Int = 1500      // 1.5s quiet DOM window marks completion
    public var maxForwardedChars: Int = 8000         // Bounds forwarded context size
    public var requireHumanApprovalPerTurn: Bool = false
}
```

### 1.4 Dual-Signal Stream Completion Detection (`WebAiAdapterRegistry.swift`)
To avoid extracting truncated streaming responses, every `WebAiAdapter` enforces a **two-signal completion gate**:

1. **Active UI Signal**: Verifies the page's "Stop generating" control has disappeared and the submit button is enabled again.
2. **DOM Stability Debounce**: Watches the latest response container via `subscribe_dom`; completion triggers only after new characters arrive and remain unchanged for `domStabilityWindowMs` (default `1500ms`).
3. **Zero-Code 3-Point Fallback**: For unfamiliar or rapidly changing web chats, users click the input field, submit button, and response container once to save a reusable `WebAiCustomAdapter` (storing selectors only, never credentials).

### 1.5 State Machine & Prompt-Injection Defense (`MultiAiRelayEngine.swift`)
- **States**: `idle` -> `validating` -> `sendingToParticipant(index)` -> `waitingForStream(index)` -> `awaitingHumanApproval` -> `completed` / `paused` / `stopped` / `failed(reason)`.
- **Fail-Closed Preflight**: Confirms every participating tab is alive, non-incognito, and outside `OraAIZeroAIDomainGuard`. Any unexpected cross-origin navigation or tab closure aborts immediately.
- **Explicit Data Fencing**: Strips zero-width/control characters, truncates to `maxForwardedChars`, and wraps forwarded text:
  ```text
  [Prism Multi-AI Relay | Round {round}/{maxRounds} | From: {senderDisplayName}]
  ---
  {sanitizedResponseText}
  ---
  {optionalReceiverRolePrompt}
  ```
- **Kill Switch**: Immediate Stop button and `Esc` shortcut cancel active tasks and DOM subscriptions cleanly.

---

## 2. Feature B: Remote MCP Gateway (HTTPS Relay/Tunnel + OAuth 2.1)

### 2.1 Architecture

```text
[Cloud AI Client: ChatGPT / Claude Web / Gemini / Antigravity Cloud]
        │  HTTPS + OAuth 2.1 Bearer Access Token (S256 PKCE)
        ▼
[Cloudflare Worker + SQLite Durable Object Relay (or Optional cloudflared Tunnel)]
        │  Authenticated WSS / Loopback Forward
        ▼
[Rust prism-mcp-server (127.0.0.1:<port>, --remote-mode)]
        │  1. Strict Host allowlist (--allowed-public-host or loopback)
        │  2. OAuth 2.1 + PKCE + short-lived token & scope validation
        │  3. Native macOS NSPanel user consent gate
        ▼
[AuthenticatedSessionBridgeServer (127.0.0.1:<bridge_port>)]
        │  Zero-AI domain enforcement + Red-Action confirmation
        ▼
[Live Prism.app Browser Tabs]
```

### 2.2 Rust `crates/prism-mcp` OAuth 2.1 & Remote Controls
- **Opt-In CLI Flags** (disabled by default):
  - `--remote-mode`
  - `--allowed-public-host <fqdn>` (exact FQDN only; rejects wildcards and raw IPs)
  - `--consent-bridge-file <path>`
- **MCP Authorization Endpoints**:
  1. `GET /.well-known/oauth-protected-resource` (`scopes_supported`: `prism:read`, `prism:act`, `prism:debug`)
  2. `GET /.well-known/oauth-authorization-server` (`code_challenge_methods_supported: ["S256"]`)
  3. `POST /oauth/register` (RFC 7591 Dynamic Client Registration; requires HTTPS or `127.0.0.1` redirect URIs)
  4. `GET /oauth/authorize` (enforces `S256` PKCE, triggers native AppKit `NSPanel` consent, issues 60s single-use authorization code)
  5. `POST /oauth/token` (verifies PKCE `code_verifier`, issues 30-minute access token and single-use rotating refresh token)
  6. `POST /oauth/revoke` (shared with the toolbar Kill Switch for immediate revocation)
- **Enforcement**: Strict `Host` allowlist, `403 insufficient_scope` when read-only tokens invoke write tools, and per-minute sliding-window rate limiting.

### 2.3 macOS Relay / Tunnel & Consent UI
- `PrismOfficialRelayClient.swift`: Persistent WebSocket client connecting to the Cloudflare Workers + SQLite Durable Object relay (`relay/cloudflare-worker/`) for a zero-config fixed HTTPS endpoint (`/d/<device_id>/mcp`).
- `RemoteMcpTunnelController.swift`: Unified controller supporting Official Relay, Cloudflare Quick Tunnel, and Named Tunnel modes with clean teardown and toolbar status indicator + one-click Kill Switch.
- `RemoteMcpConsentPanel.swift`: Native AppKit `NSPanel` approval sheet defaulting to `prism:read` (requiring explicit opt-in for `prism:act`).

---

## 3. Phased Verification Criteria

- **Phase 1 (Multi-AI Tab Relay)**: Deterministic unit tests covering state transitions, 20-round cap, Zero-AI rejection, injection fencing, and tab-close aborts, plus live multi-tab verification.
- **Phase 2 (Rust OAuth 2.1 & Host Allowlist)**: `cargo test --workspace` verifying loopback defaults, host allowlist enforcement, `S256` PKCE checks, scope isolation (`403`), and immediate token revocation (`401`).
- **Phase 3 (macOS Relay / Tunnel & Consent UI)**: `swift test` verifying fixed-URL relay handshake, tunnel lifecycle cleanup, Kill Switch revocation, and zero leaked subprocesses.
