import AppKit
import CefBridge
import Foundation
import PrismAppCore
import PrismCoreService
import Testing

private final class RelayDomCdpMockBox: @unchecked Sendable {
    struct Call: Sendable {
        let method: String
        let paramsJSON: String
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _invalidated = false
    let responder: @Sendable (String, String) -> String?

    init(responder: @escaping @Sendable (String, String) -> String?) {
        self.responder = responder
    }

    var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }

    func record(method: String, paramsJSON: String) {
        lock.lock()
        _calls.append(Call(method: method, paramsJSON: paramsJSON))
        lock.unlock()
    }

    func deliverIfAlive(hostAddr: UInt, messageID: Int32, payload: String) {
        lock.lock()
        defer { lock.unlock() }
        guard !_invalidated, let rawHost = OpaquePointer(bitPattern: hostAddr) else {
            return
        }
        "DevTools.MethodResult".withCString { mPtr in
            payload.withCString { pPtr in
                _ = prism_cef_host_deliver_cdp_response(rawHost, mPtr, messageID, true, pPtr, nil)
            }
        }
    }

    func invalidate() {
        lock.lock()
        _invalidated = true
        lock.unlock()
    }
}

private let relayDomCdpTrampoline: PrismCdpTransportCallback = {
    handle, _, messageID, methodPtr, paramsPtr, rawCtx in
    guard let rawCtx else { return false }
    let box = Unmanaged<RelayDomCdpMockBox>.fromOpaque(rawCtx).takeUnretainedValue()
    let method = String(cString: methodPtr)
    let params = paramsPtr.map { String(cString: $0) } ?? "{}"
    box.record(method: method, paramsJSON: params)

    guard let payload = box.responder(method, params) else {
        return true
    }
    let hostAddr = UInt(bitPattern: handle)
    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(10)) {
        box.deliverIfAlive(hostAddr: hostAddr, messageID: messageID, payload: payload)
    }
    return true
}

@Suite("CEF Locale/Accept-Language Sanitization & Live DOM Multi-AI Relay Tests", .serialized)
@MainActor
struct CefLocaleAndLiveRelayTests {
    private static func copyCString(_ fn: (UnsafeMutablePointer<CChar>?, Int) -> Int) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        _ = buffer.withUnsafeMutableBufferPointer { ptr in
            fn(ptr.baseAddress, ptr.count)
        }
        return buffer.withUnsafeBufferPointer { ptr in
            String(cString: ptr.baseAddress!)
        }
    }

    @Test("prism_cef_runtime_set_accept_languages strips ;q= weights, normalizes underscores, and resolves primary Chromium locale")
    func cefAcceptLanguagesAndPrimaryLocaleSanitization() {
        let originalCSV = Self.copyCString(prism_cef_runtime_copy_accept_languages)
        defer {
            originalCSV.withCString { prism_cef_runtime_set_accept_languages($0) }
        }

        // 1. Traditional Chinese with RFC 9110 `;q=` weights and underscore tag.
        let zhTwHeader = LanguageDownloadAutofillApplier.buildNormalizedAcceptLanguageCSV(
            interfaceLanguage: .zhTW,
            preferredLanguages: ["zh_TW", "en-US"]
        )
        zhTwHeader.withCString { prism_cef_runtime_set_accept_languages($0) }
        let cleanZhTw = Self.copyCString(prism_cef_runtime_copy_accept_languages)
        let localeZhTw = Self.copyCString(prism_cef_runtime_copy_primary_locale)
        #expect(!cleanZhTw.contains(";q="))
        #expect(cleanZhTw.hasPrefix("zh-TW,zh"))
        #expect(cleanZhTw.contains("en-US"))
        #expect(localeZhTw == "zh-TW")

        // 2. Simplified Chinese -> `zh-CN`.
        "zh-Hans,zh-CN;q=0.9,en;q=0.8".withCString { prism_cef_runtime_set_accept_languages($0) }
        #expect(Self.copyCString(prism_cef_runtime_copy_accept_languages) == "zh-Hans,zh-CN,en")
        #expect(Self.copyCString(prism_cef_runtime_copy_primary_locale) == "zh-CN")

        // 3. Japanese -> `ja`.
        "ja-JP,ja;q=0.9,en-US;q=0.8".withCString { prism_cef_runtime_set_accept_languages($0) }
        #expect(Self.copyCString(prism_cef_runtime_copy_accept_languages) == "ja-JP,ja,en-US")
        #expect(Self.copyCString(prism_cef_runtime_copy_primary_locale) == "ja")

        // 4. English -> `en-US`.
        "en-US,en;q=0.9".withCString { prism_cef_runtime_set_accept_languages($0) }
        #expect(Self.copyCString(prism_cef_runtime_copy_accept_languages) == "en-US,en")
        #expect(Self.copyCString(prism_cef_runtime_copy_primary_locale) == "en-US")
    }

    @Test("LiveBrowserRelayTransport executes real DOM adapter scripts to send prompts, observe streaming completion, and relay between ChatGPT and Gemini")
    func liveBrowserRelayTransportRunsPingPongOverLiveDomAdapters() async throws {
        let coreService = PrismCoreService(dataDir: ":memory:")
        let chatgptURL = "https://chatgpt.com/c/test-relay"
        let geminiURL = "https://gemini.google.com/app"

        func makeHost(url: String) -> OpaquePointer? {
            url.withCString { urlPtr in
                let config = PrismCefHostConfig(
                    target_kind: .mainTab,
                    target_id: nil,
                    initial_url: urlPtr,
                    width: 1440,
                    height: 900
                )
                return prism_cef_host_create(config)
            }
        }

        let chatgptHost = try #require(makeHost(url: chatgptURL))
        let geminiHost = try #require(makeHost(url: geminiURL))
        defer {
            prism_cef_host_destroy(chatgptHost)
            prism_cef_host_destroy(geminiHost)
        }

        final class SiteSimState: @unchecked Sendable {
            private let lock = NSLock()
            var promptSent = false
            var observePollsAfterSend = 0

            func markSent() {
                lock.lock()
                promptSent = true
                lock.unlock()
            }

            func nextObserve(replyText: String) -> String {
                lock.lock()
                defer { lock.unlock() }
                guard promptSent else {
                    return #"{"result":{"type":"string","value":"{\"ok\":true,\"messageCount\":0,\"latestMessageText\":\"\",\"isStreaming\":false}"}}"#
                }
                observePollsAfterSend += 1
                if observePollsAfterSend == 1 {
                    return #"{"result":{"type":"string","value":"{\"ok\":true,\"messageCount\":1,\"latestMessageText\":\"partial...\",\"isStreaming\":true}"}}"#
                }
                let escaped = replyText.replacingOccurrences(of: "\"", with: "\\\"")
                return #"{"result":{"type":"string","value":"{\"ok\":true,\"messageCount\":1,\"latestMessageText\":\""# + escaped + #"\",\"isStreaming\":false}"}}"#
            }
        }

        let chatgptState = SiteSimState()
        let geminiState = SiteSimState()

        let chatgptMock = RelayDomCdpMockBox { method, params in
            guard method == "Runtime.evaluate" else { return #"{"ok":true}"# }
            if params.contains("inputSelectors") {
                return #"{"result":{"type":"string","value":"{\"found\":true,\"inserted\":true,\"centerX\":640,\"centerY\":780}"}}"#
            }
            if params.contains("sendButtonSelectors") {
                chatgptState.markSent()
                return #"{"result":{"type":"string","value":"{\"found\":true,\"clicked\":true,\"centerX\":900,\"centerY\":780}"}}"#
            }
            if params.contains("responseContainerSelectors") {
                return chatgptState.nextObserve(replyText: "ChatGPT 觀點：區塊鏈在穩定幣清結算與合規資產代幣化最具落地潛力。")
            }
            return #"{"ok":true}"#
        }

        let geminiMock = RelayDomCdpMockBox { method, params in
            guard method == "Runtime.evaluate" else { return #"{"ok":true}"# }
            if params.contains("inputSelectors") {
                return #"{"result":{"type":"string","value":"{\"found\":true,\"inserted\":true,\"centerX\":640,\"centerY\":780}"}}"#
            }
            if params.contains("sendButtonSelectors") {
                geminiState.markSent()
                return #"{"result":{"type":"string","value":"{\"found\":true,\"clicked\":true,\"centerX\":920,\"centerY\":780}"}}"#
            }
            if params.contains("responseContainerSelectors") {
                return geminiState.nextObserve(replyText: "Gemini 回應：同意合規清結算方向，同時須考量 UX 與監管成本。")
            }
            return #"{"ok":true}"#
        }

        let retainedChatgpt = Unmanaged.passRetained(chatgptMock).toOpaque()
        let retainedGemini = Unmanaged.passRetained(geminiMock).toOpaque()
        prism_cef_host_register_cdp_transport_callback(chatgptHost, relayDomCdpTrampoline, retainedChatgpt)
        prism_cef_host_register_cdp_transport_callback(geminiHost, relayDomCdpTrampoline, retainedGemini)
        defer {
            chatgptMock.invalidate()
            geminiMock.invalidate()
            prism_cef_host_register_cdp_transport_callback(chatgptHost, nil, nil)
            prism_cef_host_register_cdp_transport_callback(geminiHost, nil, nil)
            Unmanaged<RelayDomCdpMockBox>.fromOpaque(retainedChatgpt).release()
            Unmanaged<RelayDomCdpMockBox>.fromOpaque(retainedGemini).release()
        }

        let snapChatGPT = DualTargetHostSnapshot(
            targetID: "tab-chatgpt",
            kind: .mainTab,
            url: chatgptURL,
            title: "ChatGPT",
            isActive: true
        )
        let snapGemini = DualTargetHostSnapshot(
            targetID: "tab-gemini",
            kind: .mainTab,
            url: geminiURL,
            title: "Google Gemini",
            isActive: false
        )

        var activatedTargets: [String] = []
        let provider = ClosureDualTargetHostProvider(
            activeMainTab: { snapChatGPT },
            sidePanel: { nil },
            allMainTabs: { [snapChatGPT, snapGemini] },
            cefHostHandle: { id in
                if id == "tab-chatgpt" { return chatgptHost }
                if id == "tab-gemini" { return geminiHost }
                return nil
            },
            activateTarget: { id in
                activatedTargets.append(id)
                return true
            }
        )
        let bridge = DualTargetCdpBridge(coreService: coreService, hostProvider: provider)
        defer {
            bridge.detachHost(chatgptHost)
            bridge.detachHost(geminiHost)
        }

        let transport = LiveBrowserRelayTransport(bridgeProvider: { bridge })
        let engine = MultiAiRelayEngine()
        engine.pollIntervalMs = 20

        let participants = [
            MultiAiRelayParticipant(
                targetID: "tab-chatgpt",
                displayName: "ChatGPT",
                provider: .chatgptWeb,
                allowedOrigin: "https://chatgpt.com"
            ),
            MultiAiRelayParticipant(
                targetID: "tab-gemini",
                displayName: "Google Gemini",
                provider: .geminiWeb,
                allowedOrigin: "https://gemini.google.com"
            ),
        ]

        let guardrails = MultiAiRelayGuardrails(
            maxRounds: 1,
            perTurnTimeoutSeconds: 10,
            domStabilityWindowMs: 50,
            maxForwardedChars: 4000,
            requireHumanApprovalPerTurn: false
        )

        try await engine.start(
            participants: participants,
            initialPrompt: "你們對於區塊鏈未來的產品開發潛力如何評估其價值？",
            mode: .pingPong,
            guardrails: guardrails,
            transport: transport
        )

        #expect(engine.state == .completed(totalRounds: 1))
        #expect(engine.transcript.count == 2)
        #expect(engine.transcript[0].senderDisplayName == "ChatGPT")
        #expect(engine.transcript[0].messageText.contains("穩定幣清結算"))
        #expect(engine.transcript[1].senderDisplayName == "Google Gemini")
        #expect(engine.transcript[1].messageText.contains("合規清結算方向"))
        // Default `silentBackgroundMode == true` MUST relay completely in background without switching tabs.
        #expect(activatedTargets.isEmpty)

        // Verify Gemini received the sanitized relay message containing ChatGPT's reply.
        let geminiInsertedChatgptReply = geminiMock.calls.contains { call in
            call.method == "Runtime.evaluate"
                && call.paramsJSON.contains("inputSelectors")
                && call.paramsJSON.contains("穩定幣清結算")
        }
        #expect(geminiInsertedChatgptReply == true)
    }

    @Test("LiveBrowserRelayTransport fails fast with clear error when prompt input box is missing in DOM")
    func liveBrowserRelayTransportFailsFastWhenInputMissing() async throws {
        let coreService = PrismCoreService(dataDir: ":memory:")
        let targetURL = "https://chatgpt.com/"
        let host: OpaquePointer? = targetURL.withCString { urlPtr in
            let config = PrismCefHostConfig(
                target_kind: .mainTab,
                target_id: nil,
                initial_url: urlPtr,
                width: 1280,
                height: 800
            )
            return prism_cef_host_create(config)
        }
        let liveHost = try #require(host)
        defer { prism_cef_host_destroy(liveHost) }

        let missingMock = RelayDomCdpMockBox { method, params in
            if method == "Runtime.evaluate" && params.contains("inputSelectors") {
                return #"{"result":{"type":"string","value":"{\"found\":false,\"inserted\":false}"}}"#
            }
            return #"{"ok":true}"#
        }
        let retained = Unmanaged.passRetained(missingMock).toOpaque()
        prism_cef_host_register_cdp_transport_callback(liveHost, relayDomCdpTrampoline, retained)
        defer {
            missingMock.invalidate()
            prism_cef_host_register_cdp_transport_callback(liveHost, nil, nil)
            Unmanaged<RelayDomCdpMockBox>.fromOpaque(retained).release()
        }

        let snap = DualTargetHostSnapshot(
            targetID: "tab-chatgpt-missing",
            kind: .mainTab,
            url: targetURL,
            title: "ChatGPT",
            isActive: true
        )
        let provider = ClosureDualTargetHostProvider(
            activeMainTab: { snap },
            sidePanel: { nil },
            allMainTabs: { [snap] },
            cefHostHandle: { _ in liveHost },
            activateTarget: { _ in true }
        )
        let bridge = DualTargetCdpBridge(coreService: coreService, hostProvider: provider)
        defer { bridge.detachHost(liveHost) }

        let transport = LiveBrowserRelayTransport(bridgeProvider: { bridge })
        let chatgptAdapter = try #require(WebAiAdapterRegistry.builtInAdapters.first(where: { $0.provider == .chatgptWeb }))

        var threwTransportError = false
        do {
            try await transport.sendPrompt(to: "tab-chatgpt-missing", text: "Hello", adapter: chatgptAdapter)
        } catch let err as MultiAiRelayError {
            if case .transportFailure = err {
                threwTransportError = true
            }
        }
        #expect(threwTransportError == true)
    }
}
