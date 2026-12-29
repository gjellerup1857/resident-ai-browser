import AppKit
import Foundation
import os
import PrismCoreService
import PrismSecurity
import Testing
@testable import PrismAppCore

@Suite("Option B Side Panel Multi-AI Relay & Ora/Web-LLM MCP Browser Control")
@MainActor
struct SidePanelRelayAndMcpBridgeTests {
    // MARK: - Helpers

    private func makeIsolatedWindow() -> (BrowserWindowController, UserDefaults, String) {
        let suiteName = "com.projectprism.tests.sidepanelmcp.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let core = PrismCoreService(dataDir: ":memory:")
        let store = BookmarkHistoryStore(storageURL: nil)
        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let authGate = LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated))
        let controller = BrowserWindowController(
            coreService: core,
            initialURL: "https://example.com/",
            notificationCenter: NotificationCenter(),
            preferencesStore: defaults,
            bookmarkHistoryStore: store,
            keychainStore: keychain,
            authGate: authGate
        )
        return (controller, defaults, suiteName)
    }

    // MARK: - 1. Option B: Dedicated Multi-AI Relay Slot on 44px Side Panel Rail

    @Test("Side panel 44px rail hosts independent Multi-AI Relay entry below Ora AI with clean slot switching")
    func sidePanelIndependentMultiAiRelaySlotAndGeometry() throws {
        let (controller, defaults, suiteName) = makeIsolatedWindow()
        defer {
            controller.performCleanupOnClose()
            defaults.removePersistentDomain(forName: suiteName)
        }

        let sidePanel = controller.sidePanelController
        sidePanel.showOraAIPanel(animated: false)
        let contentView = try #require(controller.window?.contentView)
        contentView.layoutSubtreeIfNeeded()

        #expect(sidePanel.activeContentKind == .oraAI)
        #expect(sidePanel.railView.isCustomPanelVisible == true)
        #expect(sidePanel.railView.isRelayPanelVisible == false)
        #expect(sidePanel.railView.multiAiRelayButtonSymbolName == "bubble.left.and.bubble.right")

        // Verify vertical geometry on the 44px rail: Ora AI above Multi-AI Relay, MCP Bridge above AI Read / + / > / X.
        let oraFrame = sidePanel.railView.oraAIButtonFrameInRail
        let relayFrame = sidePanel.railView.multiAiRelayButtonFrameInRail
        let mcpFrame = sidePanel.railView.mcpBridgeButtonFrameInRail
        let addFrame = sidePanel.railView.addButtonFrameInRail
        #expect(oraFrame.minY > relayFrame.maxY)
        #expect(relayFrame.minY > mcpFrame.maxY)
        #expect(mcpFrame.minY > addFrame.maxY)

        // Clicking the dedicated Multi-AI Relay rail button switches smoothly into the independent Relay slot.
        sidePanel.railView.simulateMultiAiRelayButtonClick()
        #expect(sidePanel.layoutMode == .expanded)
        #expect(sidePanel.activeContentKind == .multiAiRelay)
        #expect(controller.multiAiRelaySidebarView != nil)
        #expect(sidePanel.railView.isRelayPanelVisible == true)
        #expect(sidePanel.railView.isCustomPanelVisible == false)
        #expect(sidePanel.relayPanelView === controller.multiAiRelaySidebarView)

        // Clicking again collapses cleanly to 44px rail without discarding the view.
        sidePanel.railView.simulateMultiAiRelayButtonClick()
        #expect(sidePanel.layoutMode == .railOnly)

        // Clicking toolbar Multi-AI Relay button re-opens the docked sidebar slot (Option B).
        controller.toolbar(controller.toolbarView, didClickMultiAiRelayButton: controller.toolbarView.multiAiRelayAnchorView)
        #expect(sidePanel.layoutMode == .expanded)
        #expect(sidePanel.activeContentKind == .multiAiRelay)
        #expect(sidePanel.railView.isRelayPanelVisible == true)

        // Switching back to Ora AI keeps both views intact and mutually isolated.
        sidePanel.railView.simulateOraAIButtonClick()
        #expect(sidePanel.activeContentKind == .oraAI)
        #expect(sidePanel.railView.isCustomPanelVisible == true)
        #expect(sidePanel.railView.isRelayPanelVisible == false)
    }

    // MARK: - 2. Ora AI Auto-Synced Built-In Prism Browser Control MCP

    @Test("OraMcpClientManager syncs loopback Prism Browser MCP in-memory only, rejects remote non-loopback, and executes tools/call with bearer auth")
    func oraBuiltInPrismBrowserMcpSyncAndDispatch() async throws {
        final class MockMcpHTTPTransport: OraAIHTTPTransport, Sendable {
            private struct State: Sendable {
                var capturedAuthHeaders: [String] = []
                var capturedMethods: [String] = []
            }
            private let state = OSAllocatedUnfairLock<State>(initialState: State())

            var capturedAuthHeaders: [String] {
                state.withLock { $0.capturedAuthHeaders }
            }

            func data(for request: URLRequest) async throws -> OraAIHTTPResponse {
                let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
                let bodyObj = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                let method = bodyObj?["method"] as? String ?? ""
                let reqID = bodyObj?["id"] as? Int ?? 1

                state.withLock { s in
                    s.capturedAuthHeaders.append(auth)
                    s.capturedMethods.append(method)
                }

                let responsePayload: [String: Any]
                switch method {
                case "initialize":
                    responsePayload = [
                        "jsonrpc": "2.0",
                        "id": reqID,
                        "result": [
                            "protocolVersion": "2024-11-05",
                            "capabilities": [:],
                            "serverInfo": ["name": "prism-mcp-server", "version": "1.0.0"],
                        ],
                    ]
                case "tools/list":
                    responsePayload = [
                        "jsonrpc": "2.0",
                        "id": reqID,
                        "result": [
                            "tools": [
                                [
                                    "name": "prism_list_targets",
                                    "description": "List open browser tabs and @sidepanel",
                                    "inputSchema": ["type": "object", "properties": [:]],
                                ],
                                [
                                    "name": "prism_read_page",
                                    "description": "Read active tab content",
                                    "inputSchema": ["type": "object", "properties": [:]],
                                ],
                            ],
                        ],
                    ]
                case "tools/call":
                    responsePayload = [
                        "jsonrpc": "2.0",
                        "id": reqID,
                        "result": [
                            "content": [
                                ["type": "text", "text": #"{"targets":[{"target_id":"@active_tab","url":"https://example.com"}]}"#],
                            ],
                            "isError": false,
                        ],
                    ]
                default:
                    responsePayload = ["jsonrpc": "2.0", "id": reqID, "result": [:]]
                }

                let bodyData = try JSONSerialization.data(withJSONObject: responsePayload)
                return OraAIHTTPResponse(
                    statusCode: 200,
                    contentType: "application/json",
                    headers: [
                        "content-type": "application/json",
                        "mcp-session-id": "sess-prism-1",
                    ],
                    body: bodyData
                )
            }

            func stream(for request: URLRequest) -> AsyncThrowingStream<OraAIHTTPStreamEvent, Error> {
                AsyncThrowingStream { continuation in
                    continuation.finish(throwing: OraAIClientError.invalidResponse("unused in mock"))
                }
            }
        }

        let suiteName = "com.projectprism.tests.oramcp.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let mockTransport = MockMcpHTTPTransport()
        let manager = OraMcpClientManager(
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            userDefaults: defaults,
            httpTransport: mockTransport,
            notificationCenter: NotificationCenter()
        )

        // Security guard: reject non-loopback endpoints.
        let nonLoopback = URL(string: "https://evil.example.com/mcp")!
        #expect(manager.syncBuiltInPrismBrowserMcp(endpointURL: nonLoopback, bearerToken: nil) == false)

        // Accept strict 127.0.0.1 loopback endpoint with ephemeral bearer token + remote public URL notice.
        let loopback = URL(string: "http://127.0.0.1:43123/mcp")!
        let token = RedactedSecretValue(utf8String: "ephemeral-secret-token-xyz")
        let synced = manager.syncBuiltInPrismBrowserMcp(
            endpointURL: loopback,
            bearerToken: token,
            remotePublicEndpoint: "https://user-demo.prism.example/mcp"
        )
        #expect(synced == true)
        #expect(manager.isBuiltInPrismBrowserMcpConnected == true)
        #expect(manager.builtInRemotePublicEndpoint == "https://user-demo.prism.example/mcp")

        // Verify zero persistence of ephemeral built-in server or secret token into UserDefaults.
        #expect(defaults.data(forKey: OraMcpClientManager.Keys.servers) == nil)

        // Discover tools & execute a real JSON-RPC `tools/call` carrying the in-memory Bearer token.
        let tools = try await manager.testConnectionAndSyncTools(
            serverID: OraMcpClientManager.builtInPrismBrowserServerID
        )
        #expect(tools.map(\.name) == ["prism_list_targets", "prism_read_page"])

        let callOutput = try await manager.callTool(
            serverID: OraMcpClientManager.builtInPrismBrowserServerID,
            toolName: "prism_list_targets",
            argumentsJSON: "{}"
        )
        #expect(!callOutput.isError)
        #expect(callOutput.text.contains("@active_tab"))
        #expect(mockTransport.capturedAuthHeaders.allSatisfy { $0 == "Bearer ephemeral-secret-token-xyz" })

        manager.clearBuiltInPrismBrowserMcp()
        #expect(!manager.isBuiltInPrismBrowserMcpConnected)
        #expect(manager.builtInRemotePublicEndpoint == nil)
    }

    // MARK: - 3. Universal Side Panel Web-LLM <-> MCP Bridge

    @Test("SidePanelMcpToolCallParser parses prism-mcp blocks, ignores ordinary JSON, and hard-blocks security policy tools")
    func sidePanelMcpParserSecurityAndParsing() {
        let normalReply = """
        Here is a sample config:
        ```json
        {"name": "demo", "value": 42}
        ```
        """
        #expect(SidePanelMcpToolCallParser.extractLatestToolCall(from: normalReply) == nil)

        // Hard security invariant (`AGENTS.md §3.2`): forbidden security policy tools must be rejected.
        let forbiddenReply = """
        ```prism-mcp
        {"tool": "update_security_policy", "arguments": {"zero_ai_domains_enabled": false}}
        ```
        """
        #expect(SidePanelMcpToolCallParser.extractLatestToolCall(from: forbiddenReply) == nil)

        // Valid fenced prism-mcp block parses cleanly, selecting the newest block when multiple exist.
        let validReply = """
        First:
        ```prism-mcp
        {"tool": "prism_list_targets", "arguments": {}}
        ```
        Next:
        ```prism-mcp
        {"tool": "prism_read_page", "arguments": {"target_id": "@active_tab", "mode": "reader"}}
        ```
        """
        let parsed = SidePanelMcpToolCallParser.extractLatestToolCall(from: validReply)
        #expect(parsed != nil)
        #expect(parsed?.toolName == "prism_read_page")
        #expect(parsed?.argumentsJSON.contains("@active_tab") == true)
    }

    @Test("SidePanelWebLlmMcpBridge executes tool calls, returns results to web LLM, aborts on origin drift, and respects Esc emergency stop")
    func sidePanelWebLlmBridgeEndToEndAndOriginLock() async {
        @MainActor
        final class FakeSidePanelRuntime: SidePanelMcpBridgeRuntime {
            var currentURL: String? = "https://gemini.google.com/app"
            var latestReply: String = ""
            var sentMessages: [String] = []
            var executedTools: [(String, String)] = []

            func currentSidePanelURL() -> String? { currentURL }

            func observeLatestSidePanelReply(adapter: WebAiDomAdapter) async throws -> RelayResponseObservation {
                RelayResponseObservation(
                    latestMessageText: latestReply,
                    messageCount: latestReply.isEmpty ? 0 : 1,
                    isStreaming: false
                )
            }

            func sendMessageToSidePanel(text: String, adapter: WebAiDomAdapter) async throws {
                sentMessages.append(text)
            }

            func availablePrismMcpTools() -> [OraMcpToolDescriptor] {
                [
                    OraMcpToolDescriptor(
                        serverID: OraMcpClientManager.builtInPrismBrowserServerID,
                        serverName: "Prism 瀏覽器控制 (MCP)",
                        name: "prism_read_page",
                        description: "讀取分頁內容"
                    ),
                ]
            }

            func executePrismMcpTool(toolName: String, argumentsJSON: String) async throws -> OraMcpToolCallOutput {
                executedTools.append((toolName, argumentsJSON))
                return OraMcpToolCallOutput(
                    text: "Active Tab Title: Project Prism Docs",
                    isError: false,
                    durationMs: 12
                )
            }
        }

        let (controller, defaults, suiteName) = makeIsolatedWindow()
        defer {
            controller.performCleanupOnClose()
            defaults.removePersistentDomain(forName: suiteName)
        }

        let runtime = FakeSidePanelRuntime()
        let bridge = controller.sidePanelMcpBridge
        bridge.attach(runtime: runtime)

        // 1. Bootstrap prompt injection embeds remote endpoint & tool list and sends to @sidepanel.
        let injected = await bridge.injectBootstrapPrompt(remoteEndpoint: "https://remote.prism.test/mcp")
        #expect(injected == true)
        #expect(runtime.sentMessages.count == 1)
        #expect(runtime.sentMessages[0].contains("https://remote.prism.test/mcp"))
        #expect(runtime.sentMessages[0].contains("prism_read_page"))

        // 2. Single-step execution detects tool call, dispatches via native MCP, and sends formatted result back.
        runtime.latestReply = """
        我先幫你讀取目前分頁內容：
        ```prism-mcp
        {"tool": "prism_read_page", "arguments": {"target_id": "@active_tab", "mode": "reader"}}
        ```
        """
        let didRun = await bridge.executeLatestToolCallOnce()
        #expect(didRun == true)
        #expect(runtime.executedTools.count == 1)
        #expect(runtime.executedTools[0].0 == "prism_read_page")
        #expect(runtime.sentMessages.count == 2)
        #expect(runtime.sentMessages[1].contains("Active Tab Title: Project Prism Docs"))
        #expect(bridge.executionLog.count == 1)

        // Re-running with the identical unchanged reply is deduplicated.
        let didRunDuplicate = await bridge.executeLatestToolCallOnce()
        #expect(didRunDuplicate == false)
        #expect(runtime.executedTools.count == 1)

        // 3. Auto bridge locks to origin and aborts immediately when @sidepanel navigates to another origin.
        #expect(bridge.startAutoBridge() == true)
        #expect(bridge.isAutoBridgeEnabled == true)
        #expect(bridge.boundOrigin == "https://gemini.google.com")

        runtime.currentURL = "https://untrusted-site.example.org/phish"
        let ranAfterDrift = await bridge.executeLatestToolCallOnce()
        #expect(ranAfterDrift == false)
        #expect(bridge.isAutoBridgeEnabled == false)

        // 4. Hardware Esc emergency stop aborts active auto bridge cleanly.
        runtime.currentURL = "https://gemini.google.com/app"
        #expect(bridge.startAutoBridge() == true)
        _ = controller.triggerEmergencyAgentCancel()
        #expect(bridge.isAutoBridgeEnabled == false)
    }
}
