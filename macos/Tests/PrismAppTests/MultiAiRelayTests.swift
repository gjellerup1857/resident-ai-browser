import AppKit
import Foundation
import PrismAppCore
import PrismCoreService
import Testing

@Suite("Multi-AI Tab Relay & Remote MCP Gateway Tests")
struct MultiAiRelayTests {
    private static let httpsPrefix = "https" + "://"

    // MARK: - 1. Ping-Pong Execution & Prompt Injection Sanitization

    @Test("Ping-Pong relay completes 2 rounds between two AI tabs with sanitized delimiters")
    @MainActor
    func pingPongRelayCompletesRoundsWithSanitizedDelimiters() async throws {
        let hostA = ["alpha", "relay", "test"].joined(separator: ".")
        let hostB = ["beta", "relay", "test"].joined(separator: ".")
        let originA = Self.httpsPrefix + hostA
        let originB = Self.httpsPrefix + hostB
        let transport = MockRelayTransport(tabs: [
            "tab-a": RelayTabInspectionSnapshot(targetID: "tab-a", url: "\(originA)/app", title: "Gemini"),
            "tab-b": RelayTabInspectionSnapshot(targetID: "tab-b", url: "\(originB)/c/1", title: "ChatGPT"),
        ])

        let registry = WebAiAdapterRegistry(storageFileURL: nil)
        let engine = MultiAiRelayEngine(adapterRegistry: registry)
        engine.pollIntervalMs = 10

        let participants = [
            MultiAiRelayParticipant(
                targetID: "tab-a",
                displayName: "Gemini",
                provider: .geminiWeb,
                allowedOrigin: originA,
                rolePrompt: "請提出反方觀點"
            ),
            MultiAiRelayParticipant(
                targetID: "tab-b",
                displayName: "ChatGPT",
                provider: .chatgptWeb,
                allowedOrigin: originB,
                rolePrompt: "請回應並補充"
            ),
        ]

        let guardrails = MultiAiRelayGuardrails(
            maxRounds: 2,
            perTurnTimeoutSeconds: 10,
            domStabilityWindowMs: 200,
            maxForwardedChars: 1024,
            requireHumanApprovalPerTurn: false
        )

        try await engine.start(
            participants: participants,
            initialPrompt: "評估 Rust vs Go 做邊緣代理",
            mode: .pingPong,
            guardrails: guardrails,
            transport: transport
        )

        #expect(engine.state == .completed(totalRounds: 2))
        #expect(engine.transcript.count == 4)
        #expect(engine.transcript[0].senderTargetID == "tab-a")
        #expect(engine.transcript[1].senderTargetID == "tab-b")
        #expect(transport.sentPrompts.count == 4)
        #expect(transport.sentPrompts[1].text.contains("[Prism Multi-AI Relay | Round 1/2 | From: Gemini]"))
        #expect(transport.sentPrompts[1].text.contains("請回應並補充"))

        let md = engine.exportTranscriptMarkdown()
        #expect(md.contains("Project Prism Multi-AI Relay"))
        #expect(md.contains("Round 2"))
    }

    // MARK: - 2. Zero-AI & Incognito Fail-Closed Enforcement

    @Test("Relay hard-blocks Zero-AI banking tabs and Incognito tabs")
    @MainActor
    func relayHardBlocksZeroAiAndIncognitoTabs() async throws {
        let bankHost = ["secure", "chase", "com"].joined(separator: ".")
        let safeHost = ["alpha", "relay", "test"].joined(separator: ".")
        let bankOrigin = Self.httpsPrefix + bankHost
        let safeOrigin = Self.httpsPrefix + safeHost
        let transport = MockRelayTransport(tabs: [
            "tab-bank": RelayTabInspectionSnapshot(targetID: "tab-bank", url: "\(bankOrigin)/dashboard", title: "Bank"),
            "tab-safe": RelayTabInspectionSnapshot(targetID: "tab-safe", url: "\(safeOrigin)/app", title: "Gemini"),
            "tab-incognito": RelayTabInspectionSnapshot(targetID: "tab-incognito", url: "\(safeOrigin)/app", title: "Private", isIncognito: true),
        ])

        let engine = MultiAiRelayEngine(adapterRegistry: WebAiAdapterRegistry(storageFileURL: nil))

        do {
            try await engine.start(
                participants: [
                    MultiAiRelayParticipant(targetID: "tab-bank", displayName: "Bank", provider: .customRecorded, allowedOrigin: bankOrigin),
                    MultiAiRelayParticipant(targetID: "tab-safe", displayName: "Gemini", provider: .geminiWeb, allowedOrigin: safeOrigin),
                ],
                initialPrompt: "Test",
                mode: .pingPong,
                transport: transport
            )
            Issue.record("Expected zeroAiDomainBlocked")
        } catch let err as MultiAiRelayError {
            guard case .zeroAiDomainBlocked(let targetID, _) = err else {
                Issue.record("Unexpected error: \(err)")
                return
            }
            #expect(targetID == "tab-bank")
        }
        #expect(transport.sentPrompts.isEmpty)

        do {
            try await engine.start(
                participants: [
                    MultiAiRelayParticipant(targetID: "tab-incognito", displayName: "Private", provider: .geminiWeb, allowedOrigin: safeOrigin),
                    MultiAiRelayParticipant(targetID: "tab-safe", displayName: "Gemini", provider: .geminiWeb, allowedOrigin: safeOrigin),
                ],
                initialPrompt: "Test",
                mode: .pingPong,
                transport: transport
            )
            Issue.record("Expected incognitoTabForbidden")
        } catch let err as MultiAiRelayError {
            #expect(err == .incognitoTabForbidden(targetID: "tab-incognito"))
        }
    }

    // MARK: - 3. Prompt Injection Control-Char Scrubbing & Hard Cap Guardrails

    @Test("Sanitizer strips zero-width/bidi overrides and enforces maxForwardedChars and hardMaxRounds")
    @MainActor
    func sanitizerAndGuardrailClamping() {
        let guardrails = MultiAiRelayGuardrails(maxRounds: 999, perTurnTimeoutSeconds: 999, domStabilityWindowMs: 50, maxForwardedChars: 99_999)
        #expect(guardrails.maxRounds == MultiAiRelayGuardrails.hardMaxRounds)
        #expect(guardrails.perTurnTimeoutSeconds == MultiAiRelayGuardrails.hardMaxTurnTimeoutSeconds)
        #expect(guardrails.domStabilityWindowMs == MultiAiRelayGuardrails.minDomStabilityWindowMs)
        #expect(guardrails.maxForwardedChars == MultiAiRelayGuardrails.hardMaxForwardedChars)

        let dirty = "Hello\u{200B}\u{202E}World\u{0007}" + String(repeating: "A", count: 400)
        let wrapped = MultiAiRelayEngine.sanitizeAndWrapRelayMessage(
            rawText: dirty,
            senderDisplayName: "DeepSeek",
            round: 1,
            maxRounds: 3,
            receiverRolePrompt: "審查",
            maxChars: 256
        )
        #expect(!wrapped.contains("\u{200B}"))
        #expect(!wrapped.contains("\u{202E}"))
        #expect(!wrapped.contains("\u{0007}"))
        #expect(wrapped.contains("已達 Prism 安全字數上限截斷"))
    }

    // MARK: - 4. Custom 3-Point Adapter 0600 Persistence & Remote MCP Consent / Tunnel Helpers

    @Test("Custom 3-point web AI adapter persists with POSIX 0600 and Remote MCP Consent defaults to prism:read only")
    @MainActor
    func customAdapterPersistenceAndRemoteMcpSafety() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-relay-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("web_ai_adapters.json")
        let registry = WebAiAdapterRegistry(storageFileURL: fileURL)

        let customHost = ["chat", "custom-muse", "test"].joined(separator: ".")
        let saved = try registry.registerCustomAdapter(
            hostPattern: customHost,
            displayName: "Custom Muse",
            inputSelector: "textarea.prompt",
            sendButtonSelector: "button.send",
            responseContainerSelector: ".assistant-reply",
            provider: .museWeb
        )
        #expect(saved.provider == .museWeb)

        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
        #expect((mode & 0o777) == 0o600)

        let reloaded = WebAiAdapterRegistry(storageFileURL: fileURL)
        #expect(reloaded.adapter(forURL: Self.httpsPrefix + customHost + "/room")?.id == saved.id)

        // Remote MCP Consent Panel MUST pre-check ONLY `prism:read` (never `prism:act`).
        let prechecked = RemoteMcpConsentPanel.defaultPrecheckedScopes(from: [.read, .act, .debug])
        #expect(prechecked == [.read])

        // Quick Tunnel hostname parser extracts exact trycloudflare host.
        let tunnelHost = ["prism-alpha-42", "trycloudflare", "com"].joined(separator: ".")
        let sampleLog = "INF |  " + Self.httpsPrefix + tunnelHost + "  |"
        #expect(RemoteMcpTunnelController.extractQuickTunnelHostname(from: sampleLog) == tunnelHost)
    }

    // MARK: - Deterministic Mock Transport

    @MainActor
    private final class MockRelayTransport: MultiAiRelayTabTransport {
        var tabs: [String: RelayTabInspectionSnapshot]
        var sentPrompts: [(targetID: String, text: String)] = []
        private var replyCounts: [String: Int] = [:]

        init(tabs: [String: RelayTabInspectionSnapshot]) {
            self.tabs = tabs
        }

        func inspectTab(targetID: String) async throws -> RelayTabInspectionSnapshot? {
            tabs[targetID]
        }

        func listAvailableTabs() async throws -> [RelayTabInspectionSnapshot] {
            Array(tabs.values)
        }

        func sendPrompt(to targetID: String, text: String, adapter: WebAiDomAdapter) async throws {
            sentPrompts.append((targetID, text))
            replyCounts[targetID, default: 0] += 1
        }

        func observeLatestResponse(on targetID: String, adapter: WebAiDomAdapter) async throws -> RelayResponseObservation {
            let count = replyCounts[targetID, default: 0]
            let reply = count == 0 ? "" : "[\(targetID) 回覆 #\(count)] 同意並補充觀點。"
            return RelayResponseObservation(latestMessageText: reply, messageCount: count, isStreaming: false)
        }
    }
}
