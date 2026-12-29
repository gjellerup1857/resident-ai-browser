import AppKit
import Combine
import Foundation
import PrismCoreService
import SwiftUI

// ============================================================================
// Project Prism for macOS — Side Panel Web-LLM <-> Prism MCP Browser Bridge
// ============================================================================
// Enables ANY web-based LLM loaded inside `@sidepanel` (Gemini Web, ChatGPT Web,
// Claude Web, DeepSeek Web, Muse Web, or custom chat UIs) to control the browser
// safely through Prism's real Local / Remote `prism-mcp-server` without EVER
// exposing bearer tokens or security-policy APIs to untrusted webpage JS.
//
// Architecture & Security Invariants (`AGENTS.md §3.2`):
// - Strict Opt-In: auto-execution starts OFF and locks strictly to the origin
//   active when enabled; navigating `@sidepanel` to another origin aborts it.
// - Zero Token Leakage: webpage JS never sees MCP bearer tokens or loopback URLs;
//   all `tools/call` JSON-RPC requests execute exclusively from native Swift.
// - Hard Security Filter: blocks `update_security_policy` and any security-weakening
//   tool name before dispatch; all browser actions pass through Rust `PrismGuard`
//   (Zero-AI domain policy, Cross-Origin Taint, Red-Action `NSPanel`, Audit Log).
// - Bounded Step Budget (`maxAutoStepsPerSession = 10`) + instant `<100ms` Esc stop.

/// Parsed MCP tool call emitted by a web-based LLM inside a fenced `prism-mcp` code block.
public struct ParsedSidePanelMcpToolCall: Equatable, Sendable {
    public let toolName: String
    public let argumentsJSON: String
    public let fingerprint: String

    public init(toolName: String, argumentsJSON: String, fingerprint: String) {
        self.toolName = toolName
        self.argumentsJSON = argumentsJSON
        self.fingerprint = fingerprint
    }
}

/// Execution log entry rendered in the Side Panel MCP Bridge popover.
public struct SidePanelMcpBridgeLogEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let toolName: String
    public let isError: Bool
    public let summary: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        toolName: String,
        isError: Bool,
        summary: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.toolName = toolName
        self.isError = isError
        self.summary = summary
    }
}

/// Deterministic parser & prompt generator for fenced ` ```prism-mcp ` tool call blocks.
public enum SidePanelMcpToolCallParser: Sendable {
    public static let maxResultForwardChars = 7_500

    /// Extracts the latest valid `prism-mcp` fenced JSON tool call block from `messageText`.
    /// Rejects malformed JSON, empty tool names, and any forbidden security-policy tool names.
    public static func extractLatestToolCall(from messageText: String) -> ParsedSidePanelMcpToolCall? {
        let pattern = #"```(?:prism-mcp|prism_mcp|json)\s*\n([\s\S]*?)```"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let nsText = messageText as NSString
        let matches = regex.matches(in: messageText, options: [], range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return nil }

        // Scan from newest (bottom-most) fenced block upward so we only execute the latest instruction.
        for match in matches.reversed() {
            guard match.numberOfRanges >= 2 else { continue }
            let rawBlock = nsText.substring(with: match.range(at: 1))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawBlock.isEmpty,
                  let data = rawBlock.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                continue
            }

            let rawToolName = (obj["tool"] as? String)
                ?? (obj["prism_mcp_tool"] as? String)
                ?? (obj["name"] as? String)
            guard let toolName = rawToolName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !toolName.isEmpty
            else {
                continue
            }

            // Require explicit `prism_` prefix or explicit `prism-mcp` fence tag so ordinary JSON snippets
            // in normal conversation never accidentally trigger browser tool calls.
            let fullFence = nsText.substring(with: match.range(at: 0)).lowercased()
            let isExplicitPrismFence = fullFence.hasPrefix("```prism-mcp") || fullFence.hasPrefix("```prism_mcp")
            let isExplicitPrismTool = toolName.hasPrefix("prism_") || (obj["prism_mcp_tool"] != nil)
            guard isExplicitPrismFence || isExplicitPrismTool else {
                continue
            }

            // Hard security invariant (`AGENTS.md §3.2`): never allow any webpage LLM to touch security policies.
            guard !OraMcpToolSecurityValidator.isForbiddenSecurityToolName(toolName) else {
                continue
            }

            let argsObject = (obj["arguments"] as? [String: Any])
                ?? (obj["params"] as? [String: Any])
                ?? [:]
            let argsJSON: String
            if JSONSerialization.isValidJSONObject(argsObject),
               let encoded = try? JSONSerialization.data(withJSONObject: argsObject, options: [.sortedKeys]),
               let str = String(data: encoded, encoding: .utf8)
            {
                argsJSON = str
            } else {
                argsJSON = "{}"
            }

            let fingerprint = "\(toolName)::\(argsJSON)::\(messageText.count)"
            return ParsedSidePanelMcpToolCall(
                toolName: toolName,
                argumentsJSON: argsJSON,
                fingerprint: fingerprint
            )
        }

        return nil
    }

    /// Generates a concise, deterministic bootstrap prompt explaining the live Prism MCP tools
    /// to any web-based LLM loaded in `@sidepanel`.
    public static func buildBootstrapPrompt(
        tools: [OraMcpToolDescriptor],
        remoteEndpoint: String? = nil
    ) -> String {
        let toolLines: [String]
        if tools.isEmpty {
            toolLines = [
                "- `prism_list_targets`: 列出目前開啟的分頁與目標 ID (`{}`)",
                "- `prism_read_page`: 讀取分頁內容 (`{\"target_id\":\"@active_tab\",\"mode\":\"reader\"}` 或 `\"ax_tree\"`)",
                "- `prism_navigate`: 導向指定網址 (`{\"target_id\":\"@active_tab\",\"url\":\"https://...\"}`)",
                "- `prism_act`: 點擊／輸入／捲動網頁元素 (`{\"target_id\":\"@active_tab\",\"axtree_rev\":1,\"action\":\"click\",\"node_id\":1}`)",
                "- `prism_run_dsl`: 執行多步驟瀏覽器操作腳本 (`{\"target_id\":\"@active_tab\",\"dsl\":\"...\"}`)",
                "- `prism_control_sidepanel`: 控制側邊欄 (`{\"command\":\"open\",\"url\":\"https://...\"}`)",
            ]
        } else {
            toolLines = tools.prefix(16).map { tool in
                let desc = tool.description.trimmingCharacters(in: .whitespacesAndNewlines)
                let shortDesc = desc.isEmpty ? "Prism MCP 瀏覽器工具" : String(desc.prefix(100))
                return "- `\(tool.name)`: \(shortDesc)"
            }
        }

        var lines: [String] = [
            "[Prism SidePanel MCP Bridge 已連線]",
            "你現在可以透過 Project Prism 的原生 MCP 橋接直接操作使用者的瀏覽器分頁。",
        ]
        if let remoteEndpoint, !remoteEndpoint.isEmpty {
            lines.append("（目前遠端 MCP 端點亦已同步開啟：\(remoteEndpoint)）")
        }
        lines.append("")
        lines.append("可用 MCP 工具：")
        lines.append(contentsOf: toolLines)
        lines.append("")
        lines.append("呼叫方式：當你需要讀取或操作瀏覽器時，請在回覆結尾輸出**一個**如下格式的程式碼區塊，Prism 會自動透過本機 MCP 執行並把結果回傳給你：")
        lines.append("```prism-mcp")
        lines.append(#"{"tool": "prism_list_targets", "arguments": {}}"#)
        lines.append("```")
        lines.append("請先確認已理解工具格式，並等待我告訴你要執行的瀏覽器任務。")
        return lines.joined(separator: "\n")
    }

    /// Formats a real MCP `tools/call` output safely for insertion back into the side-panel web LLM.
    public static func formatToolResultMessage(
        toolName: String,
        output: OraMcpToolCallOutput
    ) -> String {
        var cleaned = output.text
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count > maxResultForwardChars {
            let endIdx = cleaned.index(cleaned.startIndex, offsetBy: maxResultForwardChars)
            cleaned = String(cleaned[..<endIdx]) + "\n[...已達 Prism MCP 結果安全字數上限截斷]"
        }
        if cleaned.isEmpty {
            cleaned = output.isError ? "(工具回傳空錯誤)" : "(執行成功，無額外輸出)"
        }
        let statusLabel = output.isError ? "error" : "ok"
        return """
        [Prism MCP Tool Result | tool: \(toolName) | status: \(statusLabel) | \(output.durationMs)ms]
        ---
        \(cleaned)
        ---
        請根據上述真實瀏覽器回傳結果繼續下一步（若需再操作請輸出下一個 ```prism-mcp 區塊；若任務已完成請直接回覆結論）。
        """
    }
}

/// Abstract executor enabling deterministic unit testing of `SidePanelWebLlmMcpBridge`
/// alongside real live CEF `@sidepanel` + `OraMcpClientManager` dispatch.
@MainActor
public protocol SidePanelMcpBridgeRuntime: AnyObject {
    func currentSidePanelURL() -> String?
    func observeLatestSidePanelReply(adapter: WebAiDomAdapter) async throws -> RelayResponseObservation
    func sendMessageToSidePanel(text: String, adapter: WebAiDomAdapter) async throws
    func availablePrismMcpTools() -> [OraMcpToolDescriptor]
    func executePrismMcpTool(toolName: String, argumentsJSON: String) async throws -> OraMcpToolCallOutput
}

/// Live runtime binding `@sidepanel` CDP DOM automation to `OraMcpClientManager`'s built-in Prism Browser MCP.
@MainActor
public final class LiveSidePanelMcpBridgeRuntime: SidePanelMcpBridgeRuntime {
    private let bridgeProvider: @MainActor () -> DualTargetCdpBridge?
    private let sidePanelURLProvider: @MainActor () -> String?
    private let mcpManager: OraMcpClientManager
    private let transport: LiveBrowserRelayTransport

    public init(
        bridgeProvider: @escaping @MainActor () -> DualTargetCdpBridge?,
        sidePanelURLProvider: @escaping @MainActor () -> String?,
        mcpManager: OraMcpClientManager = .shared
    ) {
        self.bridgeProvider = bridgeProvider
        self.sidePanelURLProvider = sidePanelURLProvider
        self.mcpManager = mcpManager
        self.transport = LiveBrowserRelayTransport(bridgeProvider: bridgeProvider)
    }

    public func currentSidePanelURL() -> String? {
        sidePanelURLProvider()
    }

    public func observeLatestSidePanelReply(adapter: WebAiDomAdapter) async throws -> RelayResponseObservation {
        try await transport.observeLatestResponse(
            on: DualTargetConstants.sidePanelTargetID,
            adapter: adapter
        )
    }

    public func sendMessageToSidePanel(text: String, adapter: WebAiDomAdapter) async throws {
        try await transport.sendPrompt(
            to: DualTargetConstants.sidePanelTargetID,
            text: text,
            adapter: adapter
        )
    }

    public func availablePrismMcpTools() -> [OraMcpToolDescriptor] {
        _ = mcpManager.syncBuiltInFromRunningLocalServerIfAvailable()
        return mcpManager.servers
            .first(where: { $0.id == OraMcpClientManager.builtInPrismBrowserServerID })?
            .cachedTools ?? []
    }

    public func executePrismMcpTool(
        toolName: String,
        argumentsJSON: String
    ) async throws -> OraMcpToolCallOutput {
        _ = mcpManager.syncBuiltInFromRunningLocalServerIfAvailable()
        guard mcpManager.isBuiltInPrismBrowserMcpConnected else {
            throw OraMcpClientError.serverNotFound("請先開啟本機 MCP 或遠端 MCP 伺服器。")
        }
        return try await mcpManager.callTool(
            serverID: OraMcpClientManager.builtInPrismBrowserServerID,
            toolName: toolName,
            argumentsJSON: argumentsJSON,
            confirmedByUser: true
        )
    }
}

/// `@MainActor` orchestrator bridging ANY web LLM loaded in `@sidepanel` to Prism's live Local/Remote MCP Server.
@MainActor
public final class SidePanelWebLlmMcpBridge: ObservableObject {
    public static let maxAutoStepsPerSession = 10

    @Published public private(set) var isAutoBridgeEnabled: Bool = false
    @Published public private(set) var boundOrigin: String?
    @Published public private(set) var isExecutingTool: Bool = false
    @Published public private(set) var executedStepsInSession: Int = 0
    @Published public private(set) var executionLog: [SidePanelMcpBridgeLogEntry] = []
    @Published public private(set) var lastStatusMessage: String?
    @Published public private(set) var lastErrorMessage: String?

    public var onStatusDidChange: (() -> Void)?
    public var pollIntervalMs: Int = 900

    private let adapterRegistry: WebAiAdapterRegistry
    private var runtime: SidePanelMcpBridgeRuntime?
    private var monitorTask: Task<Void, Never>?
    private var handledFingerprints: Set<String> = []
    private var lastObservedCandidateText: String = ""
    private var candidateStableTicks: Int = 0

    public init(adapterRegistry: WebAiAdapterRegistry = .shared) {
        self.adapterRegistry = adapterRegistry
    }

    deinit {
        monitorTask?.cancel()
    }

    public func attach(runtime: SidePanelMcpBridgeRuntime) {
        self.runtime = runtime
    }

    /// Injects the live MCP tool protocol bootstrap prompt into the active `@sidepanel` web LLM composer
    /// and copies it to the system pasteboard as a fallback for custom/non-standard chat UIs.
    @discardableResult
    public func injectBootstrapPrompt(remoteEndpoint: String? = nil) async -> Bool {
        guard let runtime else {
            lastErrorMessage = "側邊欄橋接尚未初始化。"
            return false
        }
        let tools = runtime.availablePrismMcpTools()
        let prompt = SidePanelMcpToolCallParser.buildBootstrapPrompt(
            tools: tools,
            remoteEndpoint: remoteEndpoint
        )

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)

        guard let url = runtime.currentSidePanelURL(),
              let origin = MultiAiRelayEngine.canonicalOrigin(for: url)
        else {
            lastStatusMessage = "已將 MCP 工具協議複製到剪貼簿，請先在側邊欄開啟任意網頁版 AI 後貼上。"
            lastErrorMessage = nil
            return false
        }

        let adapter = resolveAdapter(forURL: url)
        do {
            try await runtime.sendMessageToSidePanel(text: prompt, adapter: adapter)
            boundOrigin = origin
            lastErrorMessage = nil
            lastStatusMessage = "已將 Prism MCP 工具協議送入側邊欄網頁 AI（\(adapter.displayName)）。"
            return true
        } catch {
            lastErrorMessage = "已複製協議到剪貼簿，但自動送出失敗（可手動 ⌘V 貼上）：\(error.localizedDescription)"
            return false
        }
    }

    /// Starts continuous auto-bridging locked strictly to the currently loaded `@sidepanel` origin.
    @discardableResult
    public func startAutoBridge() -> Bool {
        guard let runtime,
              let url = runtime.currentSidePanelURL(),
              let origin = MultiAiRelayEngine.canonicalOrigin(for: url)
        else {
            lastErrorMessage = "請先在側邊欄開啟網頁版 AI 平台（例如 ChatGPT、Claude、Gemini、DeepSeek 或 Muse）。"
            return false
        }

        stopAutoBridge(statusMessage: nil)
        boundOrigin = origin
        executedStepsInSession = 0
        lastObservedCandidateText = ""
        candidateStableTicks = 0
        isAutoBridgeEnabled = true
        lastErrorMessage = nil
        lastStatusMessage = "已啟用側邊欄 MCP 自動橋接（鎖定來源：\(origin)）"
        onStatusDidChange?()

        monitorTask = Task { @MainActor [weak self] in
            await self?.runMonitorLoop()
        }
        return true
    }

    /// Stops auto-bridging cleanly (`Esc` hardware takeover or user toggle).
    public func stopAutoBridge(statusMessage: String? = "已停止側邊欄 MCP 自動橋接。") {
        monitorTask?.cancel()
        monitorTask = nil
        let wasActive = isAutoBridgeEnabled
        isAutoBridgeEnabled = false
        isExecutingTool = false
        boundOrigin = nil
        if let statusMessage {
            lastStatusMessage = statusMessage
        }
        if wasActive {
            onStatusDidChange?()
        }
    }

    /// Immediate hardware `Esc` kill switch.
    public func emergencyStop() {
        stopAutoBridge(statusMessage: "已由 Esc 急停中止側邊欄 MCP 橋接。")
    }

    /// Manually scans the latest `@sidepanel` reply once and executes its `prism-mcp` tool call if present.
    @discardableResult
    public func executeLatestToolCallOnce() async -> Bool {
        guard let runtime,
              let url = runtime.currentSidePanelURL(),
              let origin = MultiAiRelayEngine.canonicalOrigin(for: url)
        else {
            lastErrorMessage = "側邊欄目前沒有開啟可用的網頁版 AI。"
            return false
        }
        if let locked = boundOrigin, locked != origin {
            stopAutoBridge(statusMessage: "側邊欄已切換來源（\(origin)），自動停止 MCP 橋接。")
            return false
        }

        let adapter = resolveAdapter(forURL: url)
        do {
            let obs = try await runtime.observeLatestSidePanelReply(adapter: adapter)
            guard !obs.isStreaming else {
                lastStatusMessage = "側邊欄網頁 AI 仍在生成中，請稍候完成後再執行。"
                return false
            }
            guard let parsed = SidePanelMcpToolCallParser.extractLatestToolCall(from: obs.latestMessageText) else {
                lastStatusMessage = "最新回覆中未偵測到 ```prism-mcp 工具呼叫區塊。"
                return false
            }
            guard !handledFingerprints.contains(parsed.fingerprint) else {
                lastStatusMessage = "最新工具呼叫（\(parsed.toolName)）已執行過。"
                return false
            }
            return await dispatchParsedToolCall(parsed, adapter: adapter, runtime: runtime)
        } catch {
            lastErrorMessage = error.localizedDescription
            return false
        }
    }

    // MARK: - Internal Monitor Loop

    private func runMonitorLoop() async {
        let interval = max(100, pollIntervalMs)
        while !Task.isCancelled && isAutoBridgeEnabled {
            guard let runtime else {
                stopAutoBridge(statusMessage: "橋接執行環境已中斷。")
                return
            }
            guard let currentURL = runtime.currentSidePanelURL(),
                  let currentOrigin = MultiAiRelayEngine.canonicalOrigin(for: currentURL)
            else {
                stopAutoBridge(statusMessage: "側邊欄網頁已關閉，自動停止 MCP 橋接。")
                return
            }
            if let lockedOrigin = boundOrigin, lockedOrigin != currentOrigin {
                stopAutoBridge(statusMessage: "偵測到側邊欄網域跳轉（\(currentOrigin)），已基於安全原則自動停止 MCP 橋接。")
                return
            }
            if executedStepsInSession >= Self.maxAutoStepsPerSession {
                stopAutoBridge(statusMessage: "已達單次工作階段步數上限（\(Self.maxAutoStepsPerSession) 步），請確認結果後重新啟用。")
                return
            }

            let adapter = resolveAdapter(forURL: currentURL)
            if let obs = try? await runtime.observeLatestSidePanelReply(adapter: adapter) {
                let text = obs.latestMessageText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !obs.isStreaming,
                   !text.isEmpty,
                   let parsed = SidePanelMcpToolCallParser.extractLatestToolCall(from: text),
                   !handledFingerprints.contains(parsed.fingerprint)
                {
                    if text == lastObservedCandidateText {
                        candidateStableTicks += 1
                    } else {
                        lastObservedCandidateText = text
                        candidateStableTicks = 1
                    }
                    // Require two consecutive stable polls before executing so streaming code fences finish cleanly.
                    if candidateStableTicks >= 2 {
                        _ = await dispatchParsedToolCall(parsed, adapter: adapter, runtime: runtime)
                        lastObservedCandidateText = ""
                        candidateStableTicks = 0
                    }
                }
            }

            try? await Task.sleep(for: .milliseconds(interval))
        }
    }

    @discardableResult
    private func dispatchParsedToolCall(
        _ parsed: ParsedSidePanelMcpToolCall,
        adapter: WebAiDomAdapter,
        runtime: SidePanelMcpBridgeRuntime
    ) async -> Bool {
        handledFingerprints.insert(parsed.fingerprint)
        isExecutingTool = true
        lastErrorMessage = nil
        lastStatusMessage = "正在透過 Prism MCP 執行：\(parsed.toolName)…"
        onStatusDidChange?()

        defer {
            isExecutingTool = false
            onStatusDidChange?()
        }

        let output: OraMcpToolCallOutput
        do {
            output = try await runtime.executePrismMcpTool(
                toolName: parsed.toolName,
                argumentsJSON: parsed.argumentsJSON
            )
        } catch {
            output = OraMcpToolCallOutput(
                text: error.localizedDescription,
                isError: true,
                durationMs: 0
            )
        }

        executedStepsInSession += 1
        let shortSummary = String(output.text.replacingOccurrences(of: "\n", with: " ").prefix(90))
        executionLog.insert(
            SidePanelMcpBridgeLogEntry(
                toolName: parsed.toolName,
                isError: output.isError,
                summary: shortSummary.isEmpty ? (output.isError ? "失敗" : "成功") : shortSummary
            ),
            at: 0
        )
        if executionLog.count > 20 {
            executionLog.removeLast(executionLog.count - 20)
        }

        let formattedReply = SidePanelMcpToolCallParser.formatToolResultMessage(
            toolName: parsed.toolName,
            output: output
        )
        do {
            try await runtime.sendMessageToSidePanel(text: formattedReply, adapter: adapter)
            lastStatusMessage = "已執行 \(parsed.toolName) 並將結果回傳給側邊欄網頁 AI。"
            return !output.isError
        } catch {
            lastErrorMessage = "工具 \(parsed.toolName) 已執行，但回填結果失敗：\(error.localizedDescription)"
            return false
        }
    }

    private func resolveAdapter(forURL url: String) -> WebAiDomAdapter {
        if let matched = adapterRegistry.adapter(forURL: url) {
            return matched
        }
        return WebAiDomAdapter(
            id: "generic.sidepanel_web_llm",
            provider: .customRecorded,
            displayName: URL(string: url)?.host ?? "網頁版 AI",
            hostPatterns: [],
            inputSelectors: [
                "textarea",
                "div[role='textbox'][contenteditable='true']",
                "div[contenteditable='true']",
                "input[type='text']",
            ],
            sendButtonSelectors: [
                "button[aria-label*='Send']",
                "button[aria-label*='傳送']",
                "button[aria-label*='送出']",
                "button[type='submit']",
            ],
            streamingIndicatorSelectors: [
                "button[aria-label*='Stop']",
                "button[aria-label*='停止']",
                "[data-is-streaming='true']",
                "[data-streaming='true']",
            ],
            responseContainerSelectors: [
                "[data-message-author-role='assistant']",
                "[data-role='assistant']",
                "model-response message-content",
                ".prose",
                "[class*='markdown']",
                "article",
            ],
            submitWithEnterKey: true
        )
    }
}

// MARK: - Native SwiftUI Popover for Side Panel MCP Bridge

@MainActor
public struct SidePanelMcpBridgePopoverView: View {
    @ObservedObject private var bridge: SidePanelWebLlmMcpBridge
    @ObservedObject private var localMcp: LocalMcpServerController
    @ObservedObject private var remoteTunnel: RemoteMcpTunnelController
    @ObservedObject private var oraMcp: OraMcpClientManager

    private let onEnableLocalMcp: () async -> Void
    private let onOpenMcpSettings: () -> Void
    @State private var copiedRemoteURL = false
    @State private var isStartingLocalMcp = false

    public init(
        bridge: SidePanelWebLlmMcpBridge,
        localMcp: LocalMcpServerController = .shared,
        remoteTunnel: RemoteMcpTunnelController = .shared,
        oraMcp: OraMcpClientManager = .shared,
        onEnableLocalMcp: @escaping () async -> Void,
        onOpenMcpSettings: @escaping () -> Void
    ) {
        self.bridge = bridge
        self.localMcp = localMcp
        self.remoteTunnel = remoteTunnel
        self.oraMcp = oraMcp
        self.onEnableLocalMcp = onEnableLocalMcp
        self.onOpenMcpSettings = onOpenMcpSettings
    }

    private var isMcpAvailable: Bool {
        localMcp.isRunning || oraMcp.isBuiltInPrismBrowserMcpConnected
    }

    private var remoteEndpoint: String? {
        remoteTunnel.isRunning ? remoteTunnel.status?.publicMcpEndpoint : oraMcp.builtInRemotePublicEndpoint
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("側邊欄網頁 AI ⇄ Prism MCP 橋接")
                        .font(.headline)
                    Text("讓 Ora AI 與側邊欄內開啟的任何網頁版 LLM 皆可透過 MCP 操縱瀏覽器")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider()

            // 1. Live Local / Remote MCP Status
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(isMcpAvailable ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    if remoteEndpoint != nil {
                        Text("遠端 MCP 與本機 MCP 已同步啟用")
                            .font(.subheadline.weight(.semibold))
                    } else if isMcpAvailable {
                        Text("本機 Prism MCP 已就緒（可供 Ora AI 與側邊欄使用）")
                            .font(.subheadline.weight(.semibold))
                    } else {
                        Text("Prism MCP 尚未啟動")
                            .font(.subheadline.weight(.semibold))
                    }
                    Spacer()
                }

                if let remoteEndpoint {
                    HStack(spacing: 6) {
                        Text(remoteEndpoint)
                            .font(.caption.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(copiedRemoteURL ? "已複製" : "複製遠端 URL") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(remoteEndpoint, forType: .string)
                            copiedRemoteURL = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Text("ChatGPT / Claude 網頁版可直接綁定上方 Remote MCP 端點；Gemini / DeepSeek / Muse 等任意網頁版 AI 可使用下方原生代理橋接。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else if !isMcpAvailable {
                    HStack(spacing: 8) {
                        Button {
                            isStartingLocalMcp = true
                            Task {
                                await onEnableLocalMcp()
                                isStartingLocalMcp = false
                            }
                        } label: {
                            if isStartingLocalMcp {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("一鍵啟用本機 MCP")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isStartingLocalMcp)

                        Button("前往遠端 MCP 設定…") {
                            onOpenMcpSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .padding(10)
            .background(Color.secondary.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            // 2. Universal SidePanel Web-LLM MCP Bridge Controls
            VStack(alignment: .leading, spacing: 8) {
                Toggle(isOn: Binding(
                    get: { bridge.isAutoBridgeEnabled },
                    set: { enabled in
                        if enabled {
                            _ = bridge.startAutoBridge()
                        } else {
                            bridge.stopAutoBridge()
                        }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("自動執行側邊欄網頁 AI 的 MCP 指令")
                            .font(.subheadline.weight(.medium))
                        Text("偵測 ```prism-mcp 區塊並由原生層執行，自動鎖定目前來源、最多 10 步、Esc 隨時急停")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(!isMcpAvailable)

                HStack(spacing: 8) {
                    Button("注入 MCP 工具指令到側邊欄") {
                        Task {
                            _ = await bridge.injectBootstrapPrompt(remoteEndpoint: remoteEndpoint)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!isMcpAvailable)

                    Button("單步執行最新指令") {
                        Task {
                            _ = await bridge.executeLatestToolCallOnce()
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!isMcpAvailable || bridge.isExecutingTool)
                }

                if let status = bridge.lastStatusMessage {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let err = bridge.lastErrorMessage {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            if !bridge.executionLog.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Text("最近 MCP 執行紀錄（\(bridge.executedStepsInSession)/\(SidePanelWebLlmMcpBridge.maxAutoStepsPerSession) 步）")
                        .font(.caption.weight(.semibold))
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(bridge.executionLog.prefix(6)) { entry in
                                HStack(alignment: .top, spacing: 6) {
                                    Image(systemName: entry.isError ? "xmark.circle.fill" : "checkmark.circle.fill")
                                        .foregroundStyle(entry.isError ? Color.red : Color.green)
                                        .font(.caption2)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(entry.toolName)
                                            .font(.caption.monospaced().weight(.semibold))
                                        Text(entry.summary)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                    Spacer()
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 110)
                }
            }
        }
        .padding(14)
        .frame(width: 370)
    }
}

/// Native `NSPopover` controller presenting `SidePanelMcpBridgePopoverView` from the 44px Side Panel rail.
@MainActor
public final class SidePanelMcpBridgePopoverController {
    private var popover: NSPopover?

    public var isShown: Bool {
        popover?.isShown ?? false
    }

    public init() {}

    public func toggle(
        relativeTo anchorView: NSView,
        bridge: SidePanelWebLlmMcpBridge,
        onEnableLocalMcp: @escaping () async -> Void,
        onOpenMcpSettings: @escaping () -> Void
    ) {
        if let existing = popover, existing.isShown {
            existing.performClose(nil)
            return
        }
        guard anchorView.window != nil else { return }

        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.contentViewController = NSHostingController(
            rootView: SidePanelMcpBridgePopoverView(
                bridge: bridge,
                onEnableLocalMcp: onEnableLocalMcp,
                onOpenMcpSettings: onOpenMcpSettings
            )
        )
        popover = pop
        pop.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .minX)
    }

    public func close() {
        popover?.performClose(nil)
    }
}
