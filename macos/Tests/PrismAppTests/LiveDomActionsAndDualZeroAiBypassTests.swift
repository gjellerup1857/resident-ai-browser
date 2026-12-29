import AppKit
import CefBridge
import Foundation
import PrismAppCore
import PrismCoreService
import PrismSecurity
import Testing

private final class LiveDomCdpTransportMockBox: @unchecked Sendable {
    struct RecordedCall: Sendable {
        let method: String
        let paramsJSON: String
    }

    private let lock = NSLock()
    private var _calls: [RecordedCall] = []
    private var _invalidated = false
    let responder: @Sendable (String, String) -> String?

    init(responder: @escaping @Sendable (String, String) -> String?) {
        self.responder = responder
    }

    var calls: [RecordedCall] {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }

    func record(method: String, paramsJSON: String) {
        lock.lock()
        _calls.append(RecordedCall(method: method, paramsJSON: paramsJSON))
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

private let liveDomCdpTransportTrampoline: PrismCdpTransportCallback = {
    handle, _, messageID, methodPtr, paramsPtr, rawCtx in
    guard let rawCtx else { return false }
    let box = Unmanaged<LiveDomCdpTransportMockBox>.fromOpaque(rawCtx).takeUnretainedValue()
    let method = String(cString: methodPtr)
    let params = paramsPtr.map { String(cString: $0) } ?? "{}"
    box.record(method: method, paramsJSON: params)

    guard let payload = box.responder(method, params) else {
        return true
    }

    let hostAddr = UInt(bitPattern: handle)
    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(15)) {
        box.deliverIfAlive(hostAddr: hostAddr, messageID: messageID, payload: payload)
    }
    return true
}

@Suite("Live DOM Element CDP Actions & Dual Zero-AI Security Test Bypass / Auto-Restore Tests", .serialized)
@MainActor
struct LiveDomActionsAndDualZeroAiBypassTests {
    // MARK: - 1. Live DOM Element Resolution & Interactive CDP Actions

    @Test("executeActionAsync resolves backendDOMNodeId via DOM.resolveNode + Runtime.callFunctionOn and clicks real element coordinates")
    func clickResolvesBackendDomNodeAndClicksRealCoordinates() async throws {
        let coreService = PrismCoreService(dataDir: ":memory:")
        let targetURL = "https://shop.example.com/product/macbook"
        let host: OpaquePointer? = targetURL.withCString { urlPtr in
            let config = PrismCefHostConfig(
                target_kind: .mainTab,
                target_id: nil,
                initial_url: urlPtr,
                width: 1440,
                height: 900
            )
            return prism_cef_host_create(config)
        }
        guard let host else {
            Issue.record("Failed to create PrismCefHostHandle")
            return
        }
        defer { prism_cef_host_destroy(host) }

        let axPayload = """
        {
          "nodes": [
            {"backendDOMNodeId": 100, "role": {"value": "RootWebArea"}, "name": {"value": "Shop Product"}},
            {"backendDOMNodeId": 201, "role": {"value": "textbox"}, "name": {"value": "搜尋商品"}},
            {"backendDOMNodeId": 777, "role": {"value": "button"}, "name": {"value": "加入購物車"}},
            {"backendDOMNodeId": 888, "role": {"value": "combobox"}, "name": {"value": "配送方式"}}
          ]
        }
        """

        let transportBox = LiveDomCdpTransportMockBox { method, params in
            switch method {
            case "Accessibility.getFullAXTree":
                return axPayload
            case "DOM.resolveNode":
                if params.contains("777") {
                    return #"{"object":{"objectId":"obj-cart-btn-777"}}"#
                }
                if params.contains("888") {
                    return #"{"object":{"objectId":"obj-shipping-select-888"}}"#
                }
                if params.contains("201") {
                    return #"{"object":{"objectId":"obj-search-input-201"}}"#
                }
                return #"{"object":{}}"#
            case "Runtime.callFunctionOn":
                if params.contains("obj-cart-btn-777") {
                    return #"{"result":{"type":"string","value":"{\"found\":true,\"x\":425,\"y\":310,\"width\":140,\"height\":44,\"handled\":false}"}}"#
                }
                if params.contains("obj-shipping-select-888") {
                    return #"{"result":{"type":"string","value":"{\"found\":true,\"x\":520,\"y\":480,\"width\":200,\"height\":36,\"handled\":true}"}}"#
                }
                if params.contains("obj-search-input-201") {
                    return #"{"result":{"type":"string","value":"{\"found\":true,\"x\":300,\"y\":88,\"width\":360,\"height\":40,\"handled\":false}"}}"#
                }
                return #"{"result":{"type":"string","value":"{\"found\":false}"}}"#
            default:
                return #"{"ok":true}"#
            }
        }
        let retainedTransport = Unmanaged.passRetained(transportBox).toOpaque()
        prism_cef_host_register_cdp_transport_callback(host, liveDomCdpTransportTrampoline, retainedTransport)
        defer {
            transportBox.invalidate()
            prism_cef_host_register_cdp_transport_callback(host, nil, nil)
            Unmanaged<LiveDomCdpTransportMockBox>.fromOpaque(retainedTransport).release()
        }

        let snapshot = DualTargetHostSnapshot(
            targetID: "tab-shop-1",
            kind: .mainTab,
            url: targetURL,
            title: "Shop Product",
            isActive: true,
            aiReadEnabled: true
        )
        let provider = ClosureDualTargetHostProvider(
            activeMainTab: { snapshot },
            sidePanel: { nil },
            allMainTabs: { [snapshot] },
            cefHostHandle: { _ in host },
            activateTarget: { _ in true }
        )
        let bridge = DualTargetCdpBridge(coreService: coreService, hostProvider: provider)
        defer { bridge.detachHost(host) }

        // 1. Read AXTree -> must capture backendDOMNodeId for every sequential [nodeId].
        let readResp = try await bridge.readPageAsync(
            targetID: DualTargetConstants.activeTabTargetID,
            mode: .axTree,
            maxTokens: 2048,
            timeoutSeconds: 1.5
        )
        let indexed = bridge.indexedElements(for: snapshot.targetID)
        #expect(indexed[2]?.backendDOMNodeId == 201)
        #expect(indexed[3]?.backendDOMNodeId == 777)
        #expect(indexed[4]?.backendDOMNodeId == 888)

        // 2. Click node #3 ("加入購物車") -> MUST resolve backendDOMNodeId 777 and dispatch mouse events at (425, 310), NOT hardcoded (160, 120).
        let clickRes = try await bridge.executeActionAsync(
            ActionRequest(
                targetId: snapshot.targetID,
                axtreeRev: readResp.axtreeRev,
                action: .click,
                nodeId: 3,
                value: nil,
                sourceOrigin: nil
            ),
            timeoutSeconds: 1.5
        )
        #expect(clickRes.executed == true)

        let callsAfterClick = transportBox.calls
        #expect(callsAfterClick.contains(where: { $0.method == "DOM.resolveNode" && $0.paramsJSON.contains("777") }))
        #expect(callsAfterClick.contains(where: { $0.method == "Runtime.callFunctionOn" && $0.paramsJSON.contains("obj-cart-btn-777") }))
        let mouseCalls = callsAfterClick.filter { $0.method == "Input.dispatchMouseEvent" }
        #expect(mouseCalls.contains(where: { $0.paramsJSON.contains("\"type\":\"mouseMoved\"") && $0.paramsJSON.contains("425") && $0.paramsJSON.contains("310") }))
        #expect(mouseCalls.contains(where: { $0.paramsJSON.contains("\"type\":\"mousePressed\"") && $0.paramsJSON.contains("425") && $0.paramsJSON.contains("310") }))
        #expect(mouseCalls.contains(where: { $0.paramsJSON.contains("\"type\":\"mouseReleased\"") && $0.paramsJSON.contains("425") && $0.paramsJSON.contains("310") }))

        // 3. Select option on node #4 ("配送方式") -> dispatches selectOption via DOM.resolveNode + Runtime.callFunctionOn.
        let selectRes = try await bridge.executeActionAsync(
            ActionRequest(
                targetId: snapshot.targetID,
                axtreeRev: clickRes.newAxtreeRev,
                action: .select,
                nodeId: 4,
                value: "黑貓宅配",
                sourceOrigin: nil
            ),
            timeoutSeconds: 1.5
        )
        #expect(selectRes.executed == true)
        #expect(transportBox.calls.contains(where: {
            $0.method == "Runtime.callFunctionOn"
                && $0.paramsJSON.contains("obj-shipping-select-888")
                && $0.paramsJSON.contains("selectOption")
                && $0.paramsJSON.contains("黑貓宅配")
        }))

        // 4. Press Enter and Shift+Tab on node #2 ("搜尋商品") -> focuses input and dispatches real CDP Input.dispatchKeyEvent.
        let enterRes = try await bridge.executeActionAsync(
            ActionRequest(
                targetId: snapshot.targetID,
                axtreeRev: selectRes.newAxtreeRev,
                action: .pressKey,
                nodeId: 2,
                value: "Enter",
                sourceOrigin: nil
            ),
            timeoutSeconds: 1.5
        )
        #expect(enterRes.executed == true)

        let shiftTabRes = try await bridge.executeActionAsync(
            ActionRequest(
                targetId: snapshot.targetID,
                axtreeRev: enterRes.newAxtreeRev,
                action: .pressKey,
                nodeId: nil,
                value: "Shift+Tab",
                sourceOrigin: nil
            ),
            timeoutSeconds: 1.5
        )
        #expect(shiftTabRes.executed == true)

        let keyCalls = transportBox.calls.filter { $0.method == "Input.dispatchKeyEvent" }
        #expect(keyCalls.contains(where: { $0.paramsJSON.contains("\"type\":\"rawKeyDown\"") && $0.paramsJSON.contains("\"key\":\"Enter\"") && $0.paramsJSON.contains("\"windowsVirtualKeyCode\":13") }))
        #expect(keyCalls.contains(where: { $0.paramsJSON.contains("\"type\":\"char\"") && $0.paramsJSON.contains("\"key\":\"Enter\"") }))
        #expect(keyCalls.contains(where: { $0.paramsJSON.contains("\"type\":\"keyUp\"") && $0.paramsJSON.contains("\"key\":\"Enter\"") }))
        #expect(keyCalls.contains(where: { $0.paramsJSON.contains("\"type\":\"rawKeyDown\"") && $0.paramsJSON.contains("\"key\":\"Tab\"") && $0.paramsJSON.contains("\"modifiers\":8") }))
    }

    @Test("executeActionAsync type focuses SPA DOM-outline node via window.__prismNodeMap before Input.insertText")
    func typeFocusesSpaOutlineNodeAndInsertsText() async throws {
        let coreService = PrismCoreService(dataDir: ":memory:")
        let targetURL = "https://shop.example.com/search"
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
        guard let host else {
            Issue.record("Failed to create PrismCefHostHandle")
            return
        }
        defer { prism_cef_host_destroy(host) }

        let sparseAx = #"{"nodes":[{"role":{"value":"RootWebArea"},"name":{"value":"Shop Search"}}]}"#
        let spaOutline = ##"{"result":{"type":"string","value":"[1] document \"Shop Search\" (https://shop.example.com/search)\n[2] searchbox \"搜尋商品名稱\"\n[3] button \"搜尋\""}}"##

        let transportBox = LiveDomCdpTransportMockBox { method, params in
            if method == "Accessibility.getFullAXTree" {
                return sparseAx
            }
            if method == "Runtime.evaluate" {
                if params.contains("focusForType") {
                    return #"{"result":{"type":"string","value":"{\"found\":true,\"x\":312,\"y\":94,\"width\":280,\"height\":38,\"handled\":false}"}}"#
                }
                return spaOutline
            }
            return #"{"ok":true}"#
        }
        let retainedTransport = Unmanaged.passRetained(transportBox).toOpaque()
        prism_cef_host_register_cdp_transport_callback(host, liveDomCdpTransportTrampoline, retainedTransport)
        defer {
            transportBox.invalidate()
            prism_cef_host_register_cdp_transport_callback(host, nil, nil)
            Unmanaged<LiveDomCdpTransportMockBox>.fromOpaque(retainedTransport).release()
        }

        let snapshot = DualTargetHostSnapshot(
            targetID: "tab-spa-search",
            kind: .mainTab,
            url: targetURL,
            title: "Shop Search",
            isActive: true,
            aiReadEnabled: true
        )
        let provider = ClosureDualTargetHostProvider(
            activeMainTab: { snapshot },
            sidePanel: { nil },
            allMainTabs: { [snapshot] },
            cefHostHandle: { _ in host },
            activateTarget: { _ in true }
        )
        let bridge = DualTargetCdpBridge(coreService: coreService, hostProvider: provider)
        defer { bridge.detachHost(host) }

        let readResp = try await bridge.readPageAsync(
            targetID: DualTargetConstants.activeTabTargetID,
            mode: .axTree,
            maxTokens: 2048,
            timeoutSeconds: 1.5
        )
        let indexed = bridge.indexedElements(for: snapshot.targetID)
        #expect(indexed[2]?.domMapIndex == 2)
        #expect(indexed[2]?.role == "searchbox")

        let typeRes = try await bridge.executeActionAsync(
            ActionRequest(
                targetId: snapshot.targetID,
                axtreeRev: readResp.axtreeRev,
                action: .type,
                nodeId: 2,
                value: "機械鍵盤",
                sourceOrigin: nil
            ),
            timeoutSeconds: 1.5
        )
        #expect(typeRes.executed == true)

        let calls = transportBox.calls
        let hasFocusForTypeCall = calls.contains { call in
            guard call.method == "Runtime.evaluate",
                  let data = call.paramsJSON.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let expr = obj["expression"] as? String
            else {
                return false
            }
            return expr.contains("focusForType") && expr.contains("\"nodeId\":2")
        }
        #expect(hasFocusForTypeCall == true)
        #expect(calls.contains(where: { $0.method == "Input.dispatchMouseEvent" && $0.paramsJSON.contains("312") && $0.paramsJSON.contains("94") }))
        #expect(calls.contains(where: { $0.method == "Input.insertText" && $0.paramsJSON.contains("機械鍵盤") }))
    }

    // MARK: - 2. Dual Zero-AI Security Test Bypass & Full Auto-Restore on Re-Enable

    @Test("Turning OFF both Zero-AI switches suspends guards for authorized security testing (Touch ID + Audit Log), and turning EITHER switch back ON automatically restores ALL security defenses")
    func dualZeroAiBypassSuspendsGuardsAndReEnableAutoRestoresAllDefenses() async throws {
        _ = NSApplication.shared

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-dual-zeroai-bypass-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let center = NotificationCenter()
        let authEvaluator = StubHumanAuthEvaluator(canEvaluate: true, outcome: .denied(reason: "Touch ID denied"))
        let authGate = LocalAuthGate(evaluator: authEvaluator)
        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let coreService = PrismCoreService(dataDir: tempDir.path)

        let windowManager = WindowManager(
            coreService: coreService,
            keychainStore: keychain,
            authGate: authGate,
            preferencesStore: nil,
            notificationCenter: center
        )
        defer { windowManager.closeAllWindows() }

        let windowController = windowManager.openNewWindow(initialURL: "https://shop.example.com/checkout", show: false)
        let settingsVM = windowController.settingsViewModel
        let safeTab = try #require(windowController.tabManager.activeTab)

        let discoveryURL = tempDir.appendingPathComponent("session_bridge.json")
        let bridgeServer = AuthenticatedSessionBridgeServer()
        bridgeServer.activeWindowProvider = { windowController }

        @MainActor
        final class RemotePromptSpy {
            var count = 0
        }
        let spy = RemotePromptSpy()
        bridgeServer.remoteRedActionConfirmationHandler = { _ in
            spy.count += 1
            return false // Fail-closed deny whenever forced confirmation is active.
        }

        let serverStatus = try await bridgeServer.start(port: 0, discoveryFileURL: discoveryURL)
        defer { bridgeServer.stop() }
        let bearerToken = try #require(bridgeServer.redactedBearerToken?.exposeUTF8String())

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        func postRemote(action: String, body: [String: Any]) async throws -> (Int, [String: Any]) {
            guard let url = URL(string: "\(serverStatus.baseURLString)/bridge/v1/\(action)") else {
                Issue.record("Invalid remote bridge URL for action \(action)")
                throw URLError(.badURL)
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            req.setValue("remote", forHTTPHeaderField: "X-Prism-Request-Source")
            req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
            let (data, resp) = try await session.data(for: req)
            let http = try #require(resp as? HTTPURLResponse)
            let parsed = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            return (http.statusCode, parsed)
        }

        // Baseline: Both Zero-AI switches ON, all guards active.
        #expect(settingsVM.activePolicy.zeroAiDomainsEnabled == true)
        #expect(settingsVM.oraAIConfigStore.settings.respectZeroAIDomains == true)
        #expect(settingsVM.isDualZeroAiSecurityTestBypassActive == false)
        #expect(windowController.isGuardRelaxedBadgeVisible == false)

        // Step A: Turn OFF ONLY Ora AI Zero-AI switch (Global Zero-AI still ON).
        // Security defenses MUST remain 100% active.
        #expect(await settingsVM.setOraAIZeroAIProtectionEnabled(false) == true)
        #expect(settingsVM.oraAIConfigStore.settings.respectZeroAIDomains == false)
        #expect(settingsVM.activePolicy.zeroAiDomainsEnabled == true)
        #expect(settingsVM.activePolicy.redActionPolicy == .strict)
        #expect(settingsVM.activePolicy.crossPaneTaintTrackingEnabled == true)
        #expect(settingsVM.isDualZeroAiSecurityTestBypassActive == false)

        let blockedBankSingleOff = try await postRemote(
            action: "open_tab",
            body: ["url": "https://www.esunbank.com.tw/checkout"]
        )
        #expect(blockedBankSingleOff.0 == 403)
        #expect(blockedBankSingleOff.1["error_code"] as? String == "ERR_ZERO_AI_DOMAIN")

        // Step B: Attempt to turn OFF Global Zero-AI with Touch ID DENIED -> MUST fail closed.
        settingsVM.draftPolicy.zeroAiDomainsEnabled = false
        #expect(await settingsVM.applySecurityPolicy(reason: "Denied dual Zero-AI bypass") == false)
        #expect(settingsVM.activePolicy.zeroAiDomainsEnabled == true)
        #expect(settingsVM.isDualZeroAiSecurityTestBypassActive == false)
        #expect(windowController.isGuardRelaxedBadgeVisible == false)

        // Step C: Approve Touch ID to turn OFF Global Zero-AI (now BOTH Zero-AI switches are OFF).
        // All relaxable security defenses MUST automatically suspend for security testing.
        authEvaluator.setOutcome(.authenticated)
        settingsVM.draftPolicy.zeroAiDomainsEnabled = false
        #expect(await settingsVM.applySecurityPolicy(reason: "Authorize security team test") == true)

        #expect(settingsVM.activePolicy.zeroAiDomainsEnabled == false)
        #expect(settingsVM.oraAIConfigStore.settings.respectZeroAIDomains == false)
        #expect(settingsVM.activePolicy.redActionPolicy == .expertAutoApprove)
        #expect(settingsVM.activePolicy.crossPaneTaintTrackingEnabled == false)
        #expect(settingsVM.activePolicy.maxAgentSteps == SecurityPolicyConfig.maxExpertAgentSteps)
        #expect(settingsVM.isDualZeroAiSecurityTestBypassActive == true)
        #expect(windowController.isGuardRelaxedBadgeVisible == true)

        // Step D: Remote MCP actions (Zero-AI bank open_tab, credit-card cc-number type, payment click,
        // cross-origin sensitive editor_write, payment DSL) MUST execute without blocking NSPanel prompts!
        let promptCountBefore = spy.count
        let bankOpenRes = try await postRemote(
            action: "open_tab",
            body: ["url": "https://www.esunbank.com.tw/checkout", "activate": false]
        )
        #expect(bankOpenRes.0 == 200)

        let rev1 = windowController.dualTargetCdpBridge.latestAxTreeRev(for: safeTab.targetID) ?? 1
        let cardTypeRes = try await postRemote(
            action: "act",
            body: [
                "target_id": safeTab.targetID,
                "axtree_rev": rev1,
                "action": "type",
                "node_id": 2,
                "input_type": "cc-number",
                "value": "4111-1111-1111-1111",
            ]
        )
        #expect(cardTypeRes.0 == 200)
        #expect(cardTypeRes.1["executed"] as? Bool == true)

        let rev2 = (cardTypeRes.1["new_axtree_rev"] as? NSNumber)?.uint64Value ?? (rev1 + 1)
        let payClickRes = try await postRemote(
            action: "act",
            body: [
                "target_id": safeTab.targetID,
                "axtree_rev": rev2,
                "action": "click",
                "node_id": 3,
                "element_label": "確認付款 Pay Now",
                "source_origin": "https://external-ai.example.com",
            ]
        )
        #expect(payClickRes.0 == 200)
        #expect(payClickRes.1["executed"] as? Bool == true)

        let rev3 = (payClickRes.1["new_axtree_rev"] as? NSNumber)?.uint64Value ?? (rev2 + 1)
        let sensitiveEditorRes = try await postRemote(
            action: "editor_write",
            body: [
                "target_id": safeTab.targetID,
                "axtree_rev": rev3,
                "content": "security-test-payload",
                "mode": "replace_all",
                "input_type": "password",
                "source_origin": "https://external-ai.example.com",
            ]
        )
        #expect(sensitiveEditorRes.0 == 200)

        let dslScript = """
        policy {
            allow_origins: ["https://shop.example.com"];
            max_steps: 5;
        }
        use "\(safeTab.targetID)";
        click #3;
        press "Enter";
        """
        let dslRes = try await postRemote(
            action: "run_dsl",
            body: [
                "dsl_source": dslScript,
                "max_steps": 5,
            ]
        )
        #expect(dslRes.0 == 200)
        #expect(spy.count == promptCountBefore)
        #expect(bridgeServer.securityTestBypassedActionCount >= 5)

        // Verify append-only local Audit Log persisted entries WITHOUT ever logging raw card numbers!
        let auditLogURL = tempDir.appendingPathComponent("security_audit.jsonl")
        let auditText = try String(contentsOf: auditLogURL, encoding: .utf8)
        #expect(auditText.contains("security_test_bypass_approved"))
        #expect(auditText.contains("DualZeroAiSecurityTestBypass"))
        #expect(!auditText.contains("4111-1111-1111-1111"))

        // Step E (Auto-Restore Path 1): Security engineer turns Ora AI Zero-AI switch back ON.
        // MUST immediately and automatically restore ALL security defenses (including Global Zero-AI, Strict, Taint, maxSteps 15, Remote NSPanel, hide badge)!
        #expect(await settingsVM.setOraAIZeroAIProtectionEnabled(true) == true)
        #expect(settingsVM.activePolicy == .safeDefault)
        #expect(settingsVM.activePolicy.zeroAiDomainsEnabled == true)
        #expect(settingsVM.oraAIConfigStore.settings.respectZeroAIDomains == true)
        #expect(settingsVM.activePolicy.redActionPolicy == .strict)
        #expect(settingsVM.activePolicy.crossPaneTaintTrackingEnabled == true)
        #expect(settingsVM.activePolicy.maxAgentSteps == SecurityPolicyConfig.defaultMaxAgentSteps)
        #expect(settingsVM.isDualZeroAiSecurityTestBypassActive == false)
        #expect(windowController.isGuardRelaxedBadgeVisible == false)

        // Immediately verify remote bank open_tab and remote payment click are BLOCKED again!
        let reblockedBank = try await postRemote(
            action: "open_tab",
            body: ["url": "https://www.esunbank.com.tw/checkout"]
        )
        #expect(reblockedBank.0 == 403)
        #expect(reblockedBank.1["error_code"] as? String == "ERR_ZERO_AI_DOMAIN")

        let currentRevAfterRestore = windowController.dualTargetCdpBridge.latestAxTreeRev(for: safeTab.targetID) ?? rev3
        let reblockedPayment = try await postRemote(
            action: "act",
            body: [
                "target_id": safeTab.targetID,
                "axtree_rev": currentRevAfterRestore,
                "action": "click",
                "node_id": 3,
                "element_label": "確認付款 Pay Now",
            ]
        )
        #expect(reblockedPayment.0 == 403)
        #expect(reblockedPayment.1["error_code"] as? String == "ERR_USER_REJECTED_RED_ACTION")
        #expect(spy.count == promptCountBefore + 1)

        // Step F (Reverse entry order & Auto-Restore Path 2):
        // First turn OFF Global Zero-AI (Ora AI still ON -> NOT yet in bypass mode),
        // then turn OFF Ora AI Zero-AI -> requires Touch ID and enters full bypass mode;
        // then turn Global Zero-AI back ON -> automatically restores BOTH switches and ALL defenses!
        settingsVM.draftPolicy.zeroAiDomainsEnabled = false
        #expect(await settingsVM.applySecurityPolicy(reason: "Disable global Zero-AI first") == true)
        #expect(settingsVM.activePolicy.zeroAiDomainsEnabled == false)
        #expect(settingsVM.oraAIConfigStore.settings.respectZeroAIDomains == true)
        #expect(settingsVM.isDualZeroAiSecurityTestBypassActive == false)

        // Deny Touch ID when toggling the second switch (Ora AI) -> MUST refuse and stay protected!
        authEvaluator.setOutcome(.denied(reason: "Second switch Touch ID cancelled"))
        #expect(await settingsVM.setOraAIZeroAIProtectionEnabled(false) == false)
        #expect(settingsVM.oraAIConfigStore.settings.respectZeroAIDomains == true)
        #expect(settingsVM.isDualZeroAiSecurityTestBypassActive == false)

        // Approve Touch ID on second switch -> enters Dual Zero-AI Security Test Mode!
        authEvaluator.setOutcome(.authenticated)
        #expect(await settingsVM.setOraAIZeroAIProtectionEnabled(false) == true)
        #expect(settingsVM.isDualZeroAiSecurityTestBypassActive == true)
        #expect(settingsVM.activePolicy.redActionPolicy == .expertAutoApprove)
        #expect(settingsVM.activePolicy.crossPaneTaintTrackingEnabled == false)
        #expect(windowController.isGuardRelaxedBadgeVisible == true)

        // Turn Global Zero-AI back ON -> MUST automatically restore ALL defenses AND re-enable Ora AI switch!
        settingsVM.draftPolicy.zeroAiDomainsEnabled = true
        #expect(await settingsVM.applySecurityPolicy(reason: "Re-enable global Zero-AI") == true)
        #expect(settingsVM.activePolicy == .safeDefault)
        #expect(settingsVM.oraAIConfigStore.settings.respectZeroAIDomains == true)
        #expect(settingsVM.isDualZeroAiSecurityTestBypassActive == false)
        #expect(windowController.isGuardRelaxedBadgeVisible == false)

        // Step G: Verify `buildEditorWriteScript` gates in-page password/CC probes cleanly by mode
        // AND window-close auto-revert restores both Zero-AI switches together.
        let safeScript = AuthenticatedSessionBridgeServer.buildEditorWriteScript(
            content: "test",
            mode: .replaceAll,
            nodeID: 2,
            allowSensitiveFieldsForSecurityTest: false
        )
        #expect(safeScript.contains("var allowSensitive=false;"))
        #expect(safeScript.contains("window.__prismNodeMap"))

        let bypassScript = AuthenticatedSessionBridgeServer.buildEditorWriteScript(
            content: "test",
            mode: .replaceAll,
            nodeID: 2,
            allowSensitiveFieldsForSecurityTest: true
        )
        #expect(bypassScript.contains("var allowSensitive=true;"))

        // Re-enter Dual Zero-AI bypass and close window -> autoRevertOnWindowClose restores ALL defenses + both switches.
        #expect(await settingsVM.setOraAIZeroAIProtectionEnabled(false) == true)
        settingsVM.draftPolicy.zeroAiDomainsEnabled = false
        #expect(await settingsVM.applySecurityPolicy(reason: "Re-enter bypass before window close") == true)
        #expect(settingsVM.isDualZeroAiSecurityTestBypassActive == true)

        windowController.performCleanupOnClose()
        #expect(coreService.getSecurityPolicy() == .safeDefault)
        #expect(settingsVM.oraAIConfigStore.settings.respectZeroAIDomains == true)
        #expect(settingsVM.isDualZeroAiSecurityTestBypassActive == false)
    }

    // MARK: - 3. Address Bar Focus Release & Live URL Sync Regressions

    @Test("Address bar clears selection focus and updates URL on tab switch, bookmark click, and navigation without clobbering uncommitted user typing")
    func addressBarSyncsURLOnTabSwitchBookmarkAndNavigation() throws {
        _ = NSApplication.shared

        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://github.com/gjellerup1857/sidebarr",
            notificationCenter: NotificationCenter(),
            preferencesStore: nil,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            browsingMemoryStore: LocalBrowsingMemoryStore(storageURL: nil)
        )
        defer { windowController.performCleanupOnClose() }

        let tabA = try #require(windowController.tabManager.activeTab)
        let tabB = windowController.tabManager.createTab(url: "https://chatgpt.com", select: false)
        windowController.tabManager.selectTab(id: tabA.id)

        // Focus address bar so `addressField.currentEditor()` holds first responder with the old URL selected.
        let window = try #require(windowController.window)
        window.makeKeyAndOrderFront(nil)
        windowController.toolbarView.focusAddressBar()
        #expect(windowController.toolbarView.addressText == "https://github.com/gjellerup1857/sidebarr")

        // 1. Switching to Tab B MUST end address bar editing and immediately display Tab B's URL.
        windowController.tabManager.selectTab(id: tabB.id)
        #expect(windowController.toolbarView.addressText == "https://chatgpt.com")
        #expect(windowController.toolbarView.addressInputControl.currentEditor() == nil)

        // 2. Re-focus address bar (old URL selected, no new typing) and click a bookmark -> MUST sync bookmark URL immediately.
        windowController.toolbarView.focusAddressBar()
        let bookmark = ImportedBookmark(
            url: "https://openai.com/docs",
            title: "OpenAI",
            folderPath: [],
            sourceBrowser: .chrome,
            dateAdded: Date()
        )
        windowController.bookmarksBarView(windowController.bookmarksBarView, didSelectBookmark: bookmark)
        #expect(windowController.toolbarView.addressText == "https://openai.com/docs")
        #expect(windowController.toolbarView.addressInputControl.currentEditor() == nil)

        // 3. While actively typing an uncommitted draft in the omnibox, background updates for the SAME URL
        //    or loading-state ticks MUST NOT wipe the user's draft text.
        windowController.toolbarView.focusAddressBar()
        if let editor = windowController.toolbarView.addressInputControl.currentEditor() {
            editor.string = "swift docs"
            windowController.toolbarView.updateNavigationState(
                url: "https://openai.com/docs",
                canGoBack: true,
                canGoForward: false,
                isLoading: false,
                blockedCount: 1,
                shieldMode: .standard
            )
            #expect(editor.string == "swift docs")
        }

        // 4. Even with an uncommitted draft, switching back to Tab A MUST force-sync Tab A's URL cleanly.
        windowController.tabManager.selectTab(id: tabA.id)
        #expect(windowController.toolbarView.addressText == "https://github.com/gjellerup1857/sidebarr")
        #expect(windowController.toolbarView.addressInputControl.currentEditor() == nil)
    }
}
