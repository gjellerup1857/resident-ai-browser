import AppKit
import CefBridge
import CoreGraphics
import Foundation
import ImageIO
import JavaScriptCore
import PrismAppCore
import PrismCoreService
import PrismSecurity
import Testing
import UniformTypeIdentifiers

@Suite("PRD-7 MCP Web Coding Tools, Remote Red-Tier Enforcement & CR-02 SidePanel Guard Tests", .serialized)
@MainActor
struct McpCodingToolsBridgeTests {
    // MARK: - Test Harness Helpers

    @MainActor
    private struct BridgeFixture {
        let tempDir: URL
        let coreService: PrismCoreService
        let windowController: BrowserWindowController
        let bridgeServer: AuthenticatedSessionBridgeServer
        let baseURL: String
        let bearerToken: String
        let session: URLSession
        let safeTab: TabItem
        let bankTab: TabItem

        func teardown() {
            session.finishTasksAndInvalidate()
            bridgeServer.stop()
            windowController.performCleanupOnClose()
            try? FileManager.default.removeItem(at: tempDir)
        }

        func post(
            action: String,
            body: [String: Any],
            extraHeaders: [String: String] = [:]
        ) async throws -> (statusCode: Int, json: [String: Any], rawBody: String) {
            let url = try #require(URL(string: "\(baseURL)/bridge/v1/\(action)"))
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            for (k, v) in extraHeaders {
                request.setValue(v, forHTTPHeaderField: k)
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
            let (data, response) = try await session.data(for: request)
            let http = try #require(response as? HTTPURLResponse)
            let parsed = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            let rawText = String(decoding: data, as: UTF8.self)
            return (http.statusCode, parsed, rawText)
        }
    }

    private func makeFixture(
        initialURL: String = "https://codesandbox.io/s/prism-ts-demo"
    ) async throws -> BridgeFixture {
        _ = NSApplication.shared

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-prd7-bridge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let discoveryURL = tempDir.appendingPathComponent("session_bridge.json")
        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: initialURL,
            notificationCenter: NotificationCenter(),
            preferencesStore: nil,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            browsingMemoryStore: LocalBrowsingMemoryStore(storageURL: nil)
        )

        let safeTab = try #require(windowController.tabManager.activeTab)
        if let safeHandle = safeTab.cefHost {
            prism_cef_host_resize_view(safeHandle, 1600, 900)
        }
        let bankTab = windowController.tabManager.createTab(
            url: "https://secure.chase.com/accounts/checking",
            select: false
        )
        if let bankHandle = bankTab.cefHost {
            prism_cef_host_resize_view(bankHandle, 1440, 900)
        }

        let bridgeServer = AuthenticatedSessionBridgeServer()
        bridgeServer.activeWindowProvider = { windowController }
        let status = try await bridgeServer.start(port: 0, discoveryFileURL: discoveryURL)
        let token = try #require(bridgeServer.redactedBearerToken?.exposeUTF8String())

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: config)

        return BridgeFixture(
            tempDir: tempDir,
            coreService: coreService,
            windowController: windowController,
            bridgeServer: bridgeServer,
            baseURL: status.baseURLString,
            bearerToken: token,
            session: session,
            safeTab: safeTab,
            bankTab: bankTab
        )
    }

    private static func makeSyntheticPNGData(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "McpCodingToolsBridgeTests", code: 1)
        }
        ctx.setFillColor(CGColor(red: 0.12, green: 0.34, blue: 0.78, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 0.95, green: 0.62, blue: 0.15, alpha: 1.0))
        ctx.fill(CGRect(x: 40, y: 40, width: max(10, width / 2), height: max(10, height / 2)))
        let cgImage = try #require(ctx.makeImage())
        let outData = NSMutableData()
        let dest = try #require(
            CGImageDestinationCreateWithData(outData as CFMutableData, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(dest, cgImage, nil)
        #expect(CGImageDestinationFinalize(dest))
        return outData as Data
    }

    private static func decodeJsStringLiteralBody(_ escaped: String) throws -> String {
        var result = ""
        var idx = escaped.startIndex
        while idx < escaped.endIndex {
            let ch = escaped[idx]
            if ch == "\\" {
                let nextIdx = escaped.index(after: idx)
                try #require(nextIdx < escaped.endIndex)
                let esc = escaped[nextIdx]
                switch esc {
                case "\\":
                    result.append("\\")
                    idx = escaped.index(after: nextIdx)
                case "\"":
                    result.append("\"")
                    idx = escaped.index(after: nextIdx)
                case "'":
                    result.append("'")
                    idx = escaped.index(after: nextIdx)
                case "/":
                    result.append("/")
                    idx = escaped.index(after: nextIdx)
                case "b":
                    result.append("\u{0008}")
                    idx = escaped.index(after: nextIdx)
                case "f":
                    result.append("\u{000C}")
                    idx = escaped.index(after: nextIdx)
                case "n":
                    result.append("\n")
                    idx = escaped.index(after: nextIdx)
                case "r":
                    result.append("\r")
                    idx = escaped.index(after: nextIdx)
                case "t":
                    result.append("\t")
                    idx = escaped.index(after: nextIdx)
                case "u":
                    let hexStart = escaped.index(after: nextIdx)
                    let hexEnd = escaped.index(hexStart, offsetBy: 4)
                    let hexStr = String(escaped[hexStart..<hexEnd])
                    let codePoint = try #require(UInt32(hexStr, radix: 16))
                    let scalar = try #require(Unicode.Scalar(codePoint))
                    result.append(Character(scalar))
                    idx = hexEnd
                default:
                    Issue.record("Unexpected JS escape sequence: \\\(esc)")
                    idx = escaped.index(after: nextIdx)
                }
            } else {
                result.append(ch)
                idx = escaped.index(after: idx)
            }
        }
        return result
    }

    // MARK: - 1. Input Validation Across All 4 Coding Tool Endpoints

    @Test("Input validation: editor_write 512 KiB cap & invalid mode, wait_for missing condition & timeout_ms > 15000 clamp, read_console_and_errors bounds, screenshot_viewport invalid format")
    func codingToolsInputValidationAndTimeoutClamp() async throws {
        let fixture = try await makeFixture()
        defer { fixture.teardown() }

        // 1a. `editor_write`: content > 512 KiB MUST be rejected (400).
        let oversizedContent = String(repeating: "a", count: AuthenticatedSessionBridgeServer.maxEditorWriteBytes + 1)
        let tooLarge = try await fixture.post(
            action: "editor_write",
            body: [
                "target_id": fixture.safeTab.targetID,
                "axtree_rev": 1,
                "content": oversizedContent,
                "mode": "replace_all",
            ]
        )
        #expect(tooLarge.statusCode == 400)
        #expect(tooLarge.json["error_code"] as? String == "ERR_DSL_STATIC_CHECK_FAILED")

        // 1b. `editor_write`: illegal `mode` MUST be rejected (400).
        let badMode = try await fixture.post(
            action: "editor_write",
            body: [
                "target_id": fixture.safeTab.targetID,
                "axtree_rev": 1,
                "content": "const x = 1;",
                "mode": "overwrite_everything",
            ]
        )
        #expect(badMode.statusCode == 400)
        #expect(badMode.json["error_code"] as? String == "ERR_DSL_STATIC_CHECK_FAILED")

        // 1c. `editor_write`: stale `axtree_rev` MUST be rejected with 409 + ERR_STALE_AXTREE_REV.
        let staleRev = try await fixture.post(
            action: "editor_write",
            body: [
                "target_id": fixture.safeTab.targetID,
                "axtree_rev": 99,
                "content": "const x = 1;",
                "mode": "replace_all",
            ]
        )
        #expect(staleRev.statusCode == 409)
        #expect(staleRev.json["error_code"] as? String == "ERR_STALE_AXTREE_REV")

        // 1d. `editor_write`: cross-origin `source_origin` MUST trigger ERR_TAINT_CROSS_ORIGIN (403).
        let crossOriginWrite = try await fixture.post(
            action: "editor_write",
            body: [
                "target_id": fixture.safeTab.targetID,
                "axtree_rev": 1,
                "content": "console.log('exfil');",
                "mode": "replace_all",
                "source_origin": "https://attacker.example.com",
            ]
        )
        #expect(crossOriginWrite.statusCode == 403)
        #expect(crossOriginWrite.json["error_code"] as? String == "ERR_TAINT_CROSS_ORIGIN")

        // 1e. `editor_write`: cross-pane `@sidepanel` -> main tab MUST trigger ERR_TAINT_CROSS_ORIGIN (403).
        let crossPaneWrite = try await fixture.post(
            action: "editor_write",
            body: [
                "target_id": fixture.safeTab.targetID,
                "axtree_rev": 1,
                "content": "console.log('cross-pane');",
                "mode": "insert_at_cursor",
                "source_origin": "@sidepanel",
            ]
        )
        #expect(crossPaneWrite.statusCode == 403)
        #expect(crossPaneWrite.json["error_code"] as? String == "ERR_TAINT_CROSS_ORIGIN")

        // 2a. `wait_for`: missing all wait conditions MUST be rejected (400).
        let noCondition = try await fixture.post(
            action: "wait_for",
            body: [
                "target_id": fixture.safeTab.targetID,
                "timeout_ms": 500,
            ]
        )
        #expect(noCondition.statusCode == 400)
        #expect(noCondition.json["error_code"] as? String == "ERR_DSL_STATIC_CHECK_FAILED")

        // 2b. `wait_for`: `timeout_ms > 15_000` MUST clamp strictly to `15_000` (and default = 5_000).
        #expect(AuthenticatedSessionBridgeServer.clampWaitForTimeoutMs(nil) == 5_000)
        #expect(AuthenticatedSessionBridgeServer.clampWaitForTimeoutMs(15_000) == 15_000)
        #expect(AuthenticatedSessionBridgeServer.clampWaitForTimeoutMs(60_000) == 15_000)
        #expect(AuthenticatedSessionBridgeServer.clampWaitForTimeoutMs(999_999) == 15_000)
        #expect(AuthenticatedSessionBridgeServer.clampWaitForTimeoutMs(0) == 50)

        // Verify live `wait_for` clamps `timeout_ms: 90000` -> `15000` while matching immediately when text exists.
        fixture.windowController.readerMarkdownFallbackProvider = { targetID in
            if targetID == fixture.safeTab.targetID || targetID == DualTargetConstants.activeTabTargetID {
                return "Build succeeded in 420ms\n[1] button \"Run Tests\""
            }
            return nil
        }
        let clampedWait = try await fixture.post(
            action: "wait_for",
            body: [
                "target_id": fixture.safeTab.targetID,
                "text": "Build succeeded",
                "timeout_ms": 90_000,
            ]
        )
        #expect(clampedWait.statusCode == 200)
        #expect(clampedWait.json["matched"] as? Bool == true)
        #expect((clampedWait.json["matched_condition"] as? String)?.contains("text:Build succeeded") == true)
        #expect((clampedWait.json["timeout_ms"] as? NSNumber)?.uint64Value == 15_000)
        #expect((clampedWait.json["elapsed_ms"] as? NSNumber)?.uint64Value ?? 99_999 < 3_000)

        // Verify `wait_for` returns graceful `matched: false` with omitted `matched_condition` on short timeout.
        let timedOutWait = try await fixture.post(
            action: "wait_for",
            body: [
                "target_id": fixture.safeTab.targetID,
                "text": "THIS_STRING_NEVER_APPEARS",
                "timeout_ms": 120,
            ]
        )
        #expect(timedOutWait.statusCode == 200)
        #expect(timedOutWait.json["matched"] as? Bool == false)
        #expect(timedOutWait.json["matched_condition"] == nil)
        #expect((timedOutWait.json["axtree_rev"] as? NSNumber)?.uint64Value ?? 0 >= 1)

        // 2c. `wait_for` with `role` + `label` + `network_idle_ms` via live CDP Runtime.evaluate probe.
        let safeHandleForWait = try #require(fixture.safeTab.cefHost)
        let waitTransport: PrismCdpTransportCallback = { handle, _, msgID, method, _, _ in
            let methodStr = String(cString: method)
            if methodStr == "Runtime.evaluate" {
                let payload = #"{"result":{"type":"object","value":{"matched":true,"text_ok":true,"role_label_ok":true,"network_idle_ok":true}}}"#
                return methodStr.withCString { m in
                    payload.withCString { p in
                        prism_cef_host_deliver_cdp_response(handle, m, msgID, true, p, nil)
                    }
                }
            }
            return false
        }
        prism_cef_host_register_cdp_transport_callback(safeHandleForWait, waitTransport, nil)
        defer { prism_cef_host_register_cdp_transport_callback(safeHandleForWait, nil, nil) }

        let roleAndIdleWait = try await fixture.post(
            action: "wait_for",
            body: [
                "target_id": fixture.safeTab.targetID,
                "role": "button",
                "label": "Run Tests",
                "network_idle_ms": 60,
                "timeout_ms": 1500,
            ]
        )
        #expect(roleAndIdleWait.statusCode == 200)
        #expect(roleAndIdleWait.json["matched"] as? Bool == true)
        #expect((roleAndIdleWait.json["matched_condition"] as? String)?.contains("role:button") == true)
        #expect((roleAndIdleWait.json["matched_condition"] as? String)?.contains("label:Run Tests") == true)
        #expect((roleAndIdleWait.json["matched_condition"] as? String)?.contains("network_idle:60ms") == true)
        #expect(roleAndIdleWait.json["condition"] == nil)
        prism_cef_host_register_cdp_transport_callback(safeHandleForWait, nil, nil)

        // 3. `read_console_and_errors`: invalid boolean/limit types rejected (400).
        let badConsoleLimit = try await fixture.post(
            action: "read_console_and_errors",
            body: [
                "target_id": fixture.safeTab.targetID,
                "limit": "fifty",
            ]
        )
        #expect(badConsoleLimit.statusCode == 400)

        let badIncludeWarnings = try await fixture.post(
            action: "read_console_and_errors",
            body: [
                "target_id": fixture.safeTab.targetID,
                "include_warnings": "yes",
            ]
        )
        #expect(badIncludeWarnings.statusCode == 400)

        // 4. `screenshot_viewport`: illegal `format` MUST be rejected (400).
        for illegalFormat in ["bmp", "gif", "svg", "tiff", ""] {
            let resp = try await fixture.post(
                action: "screenshot_viewport",
                body: [
                    "target_id": fixture.safeTab.targetID,
                    "format": illegalFormat,
                ]
            )
            #expect(resp.statusCode == 400)
            #expect(resp.json["error_code"] as? String == "ERR_DSL_STATIC_CHECK_FAILED")
        }
    }

    // MARK: - 2. Zero-AI & SidePanel Hard Blocking (0 Bytes / 0 Pixels Leaked)

    @Test("Zero-AI sensitive domain blocks all 4 coding tools with ERR_ZERO_AI_DOMAIN (0 bytes/pixels leaked) and SidePanel AI-disabled returns ERR_SIDEPANEL_AI_DISABLED")
    func zeroAiAndSidePanelHardBlockingAcrossAllFourTools() async throws {
        let fixture = try await makeFixture()
        defer { fixture.teardown() }

        let bankHandle = try #require(fixture.bankTab.cefHost)
        // Seed sensitive console & failed network data on the Zero-AI bank tab to verify 0 bytes ever leak.
        _ = "BANK_ERROR_SECRET_ACCOUNT_4111".withCString { msg in
            "https://secure.chase.com/app.js".withCString { src in
                prism_cef_host_record_console_message(bankHandle, .error, msg, src, 10)
            }
        }
        _ = "POST".withCString { m in
            "https://secure.chase.com/api/transfer".withCString { u in
                "xhr".withCString { r in
                    "BANK_TRANSFER_SECRET_ERR".withCString { e in
                        prism_cef_host_record_failed_network_request(bankHandle, m, u, r, 500, e)
                    }
                }
            }
        }

        let beforeInjectionStats = prism_cef_host_get_user_injection_stats(bankHandle)

        // 1. `editor_write` on Zero-AI -> 403 ERR_ZERO_AI_DOMAIN, zero script injected.
        let bankEditor = try await fixture.post(
            action: "editor_write",
            body: [
                "target_id": fixture.bankTab.targetID,
                "axtree_rev": 1,
                "content": "const stolen = true;",
                "mode": "replace_all",
            ]
        )
        #expect(bankEditor.statusCode == 403)
        #expect(bankEditor.json["error_code"] as? String == "ERR_ZERO_AI_DOMAIN")
        let afterInjectionStats = prism_cef_host_get_user_injection_stats(bankHandle)
        #expect(afterInjectionStats.user_script_injection_count == beforeInjectionStats.user_script_injection_count)

        // 2. `wait_for` on Zero-AI -> 403 ERR_ZERO_AI_DOMAIN.
        let bankWait = try await fixture.post(
            action: "wait_for",
            body: [
                "target_id": fixture.bankTab.targetID,
                "text": "Balance",
                "timeout_ms": 200,
            ]
        )
        #expect(bankWait.statusCode == 403)
        #expect(bankWait.json["error_code"] as? String == "ERR_ZERO_AI_DOMAIN")

        // 3. `read_console_and_errors` on Zero-AI -> 403 ERR_ZERO_AI_DOMAIN, 0 leaked error strings.
        let bankConsole = try await fixture.post(
            action: "read_console_and_errors",
            body: [
                "target_id": fixture.bankTab.targetID,
                "limit": 50,
                "include_warnings": true,
            ]
        )
        #expect(bankConsole.statusCode == 403)
        #expect(bankConsole.json["error_code"] as? String == "ERR_ZERO_AI_DOMAIN")
        #expect(!bankConsole.rawBody.contains("BANK_ERROR_SECRET_ACCOUNT_4111"))
        #expect(!bankConsole.rawBody.contains("BANK_TRANSFER_SECRET_ERR"))

        // 4. `screenshot_viewport` on Zero-AI -> 403 ERR_ZERO_AI_DOMAIN, 0 pixel bytes leaked.
        let bankShot = try await fixture.post(
            action: "screenshot_viewport",
            body: [
                "target_id": fixture.bankTab.targetID,
                "format": "jpeg",
                "quality": 75,
                "max_width": 1280,
            ]
        )
        #expect(bankShot.statusCode == 403)
        #expect(bankShot.json["error_code"] as? String == "ERR_ZERO_AI_DOMAIN")
        #expect(bankShot.json["data_base64"] == nil)
        #expect(bankShot.json["bytes"] == nil)
        #expect(!bankShot.rawBody.contains("data_base64"))

        // 5. SidePanel with `Allow AI Read` disabled MUST block all 4 tools with ERR_SIDEPANEL_AI_DISABLED.
        _ = try fixture.windowController.sidePanelController.open(
            url: "https://docs.example.com/sidepanel-notes",
            layoutMode: .expanded,
            aiReadEnabled: false,
            animated: false
        )

        let spCases: [(String, [String: Any])] = [
            ("editor_write", ["target_id": "@sidepanel", "axtree_rev": 1, "content": "x", "mode": "replace_all"]),
            ("wait_for", ["target_id": "@sidepanel", "text": "notes", "timeout_ms": 100]),
            ("read_console_and_errors", ["target_id": "@sidepanel", "limit": 10]),
            ("screenshot_viewport", ["target_id": "@sidepanel", "format": "jpeg"]),
        ]
        for (action, payload) in spCases {
            let resp = try await fixture.post(action: action, body: payload)
            #expect(resp.statusCode == 403, "Expected 403 for @sidepanel \(action)")
            #expect(resp.json["error_code"] as? String == "ERR_SIDEPANEL_AI_DISABLED")
        }
    }

    // MARK: - 3. Password Field Protection & Multiline TypeScript Script Generator

    @Test("editor_write double-blocks password fields (pre-check + DOM probe) and preserves exact multiline TypeScript indentation & brackets in generated Monaco/CodeMirror script")
    func passwordFieldProtectionAndMultilineTypeScriptScriptBuilder() async throws {
        let fixture = try await makeFixture()
        defer { fixture.teardown() }

        let safeHandle = try #require(fixture.safeTab.cefHost)

        // 1. Pre-check hard blocks explicit password input_type, selector, and element_label.
        let passwordPayloads: [[String: Any]] = [
            [
                "target_id": fixture.safeTab.targetID,
                "axtree_rev": 1,
                "content": "MySuperSecret!123",
                "mode": "replace_all",
                "input_type": "password",
            ],
            [
                "target_id": fixture.safeTab.targetID,
                "axtree_rev": 1,
                "content": "MySuperSecret!123",
                "mode": "insert_at_cursor",
                "selector": #"input[type="password"]"#,
            ],
            [
                "target_id": fixture.safeTab.targetID,
                "axtree_rev": 1,
                "content": "MySuperSecret!123",
                "mode": "replace_all",
                "element_label": "Account Password",
            ],
        ]
        let statsBefore = prism_cef_host_get_user_injection_stats(safeHandle)
        for payload in passwordPayloads {
            let resp = try await fixture.post(action: "editor_write", body: payload)
            #expect(resp.statusCode == 403)
            #expect(resp.json["error_code"] as? String == "ERR_USER_REJECTED_RED_ACTION")
        }
        let statsAfterPreBlock = prism_cef_host_get_user_injection_stats(safeHandle)
        #expect(statsAfterPreBlock.user_script_injection_count == statsBefore.user_script_injection_count)

        // 2. Verify JS DOM probe round-trip block when CDP Runtime.evaluate reports `blocked_reason: "password_field"`.
        let blockTransport: PrismCdpTransportCallback = { handle, _, msgID, method, _, _ in
            let methodStr = String(cString: method)
            if methodStr == "Runtime.evaluate" {
                let payload = #"{"result":{"type":"object","value":{"ok":false,"blocked_reason":"password_field","strategy":"blocked","written_chars":0}}}"#
                return methodStr.withCString { m in
                    payload.withCString { p in
                        prism_cef_host_deliver_cdp_response(handle, m, msgID, true, p, nil)
                    }
                }
            }
            return false
        }
        prism_cef_host_register_cdp_transport_callback(safeHandle, blockTransport, nil)
        defer { prism_cef_host_register_cdp_transport_callback(safeHandle, nil, nil) }

        let domBlockedResp = try await fixture.post(
            action: "editor_write",
            body: [
                "target_id": fixture.safeTab.targetID,
                "axtree_rev": 1,
                "content": "plainTextTargetingActivePasswordElement",
                "mode": "insert_at_cursor",
            ]
        )
        #expect(domBlockedResp.statusCode == 403)
        #expect(domBlockedResp.json["error_code"] as? String == "ERR_USER_REJECTED_RED_ACTION")

        // 3. Verify multiline TypeScript script generator preserves exact indentation, brackets, generics, template literals & closing tags.
        let multilineTypeScript = """
        export interface Result<T, E = Error> {
          readonly ok: boolean;
          readonly value?: T;
          readonly error?: E;
        }

        export async function formatItems<T extends { id: string }>(
          items: ReadonlyArray<T>,
          prefix = "item",
        ): Promise<Record<string, string>> {
        \tconst out: Record<string, string> = {};
        \tfor (const item of items) {
        \t\t// 保留縮排、反引號與 </script> 跳脫
        \t\tout[item.id] = `${prefix}: '${item.id}' -> "\\n"`;
        \t}
        \treturn out;
        }
        """

        let generatedScript = AuthenticatedSessionBridgeServer.buildEditorWriteScript(
            content: multilineTypeScript,
            mode: .replaceAll,
            nodeID: 42,
            selector: ".monaco-editor"
        )
        #expect(generatedScript.contains("window.monaco"))
        #expect(generatedScript.contains("monacoApi.getEditors"))
        #expect(generatedScript.contains("pushEditOperations"))
        #expect(generatedScript.contains("executeEdits"))
        #expect(generatedScript.contains(".cm-editor"))
        #expect(generatedScript.contains("codemirror6_dispatch"))
        #expect(generatedScript.contains(".CodeMirror"))
        #expect(generatedScript.contains("HTMLTextAreaElement.prototype"))
        #expect(generatedScript.contains("execCommand('insertText'"))
        #expect(generatedScript.contains(#"input[type="password"]"#))
        #expect(generatedScript.contains("blocked_reason:'password_field'"))
        #expect(!generatedScript.contains("</script>"))

        // Extract `var content="...";` literal and confirm lossless round-trip of indentation & brackets.
        let marker = "var content=\""
        let markerRange = try #require(generatedScript.range(of: marker))
        let afterMarker = generatedScript[markerRange.upperBound...]
        let endLineRange = try #require(afterMarker.range(of: "\";\n"))
        let escapedContentBody = String(afterMarker[..<endLineRange.lowerBound])
        let roundTrippedTS = try Self.decodeJsStringLiteralBody(escapedContentBody)
        #expect(roundTrippedTS == multilineTypeScript)

        // 4. Verify live `POST /bridge/v1/editor_write` with Monaco CDP transport returns structured `ok: true` + `strategy: "monaco_model"`.
        let monacoOkTransport: PrismCdpTransportCallback = { handle, _, msgID, method, _, _ in
            let methodStr = String(cString: method)
            if methodStr == "Runtime.evaluate" {
                let payload = #"{"result":{"type":"object","value":{"ok":true,"strategy":"monaco_model","written_chars":321}}}"#
                return methodStr.withCString { m in
                    payload.withCString { p in
                        prism_cef_host_deliver_cdp_response(handle, m, msgID, true, p, nil)
                    }
                }
            }
            return false
        }
        prism_cef_host_register_cdp_transport_callback(safeHandle, monacoOkTransport, nil)

        let writeOk = try await fixture.post(
            action: "editor_write",
            body: [
                "target_id": fixture.safeTab.targetID,
                "axtree_rev": 1,
                "node_id": 42,
                "content": multilineTypeScript,
                "mode": "replace_all",
            ]
        )
        #expect(writeOk.statusCode == 200)
        // BLK-02: Verify 1:1 alignment with Rust `EditorWriteOutput` schema fields.
        #expect(writeOk.json["target_id"] as? String == fixture.safeTab.targetID)
        #expect(writeOk.json["executed"] as? Bool == true)
        #expect(writeOk.json["mode"] as? String == "replace_all")
        #expect((writeOk.json["bytes_written"] as? NSNumber)?.intValue == multilineTypeScript.utf8.count)
        #expect((writeOk.json["new_axtree_rev"] as? NSNumber)?.uint64Value == 1)
        #expect((writeOk.json["message"] as? String)?.contains("monaco_model") == true)
        #expect(writeOk.json["strategy"] as? String == "monaco_model")
        #expect((writeOk.json["written_chars"] as? NSNumber)?.intValue == 321)
    }

    // MARK: - 4. Console/Network Error Sanitization & Viewport Screenshot Resize/Compression

    @Test("read_console_and_errors sanitizes Cookie/Authorization/Query secrets and flags untrusted_web_content; screenshot_viewport scales <= max_width and stays <= 2 MiB")
    func consoleErrorSanitizationAndViewportScreenshotCompression() async throws {
        let fixture = try await makeFixture()
        defer { fixture.teardown() }

        let safeHandle = try #require(fixture.safeTab.cefHost)
        _ = "Uncaught TypeError: Bearer SECRET_JWT_ALPHA_123 failed on https://user:pw@api.example.com/v1/run?api_key=TOP_SECRET_KEY&ok=1#access_token=FRAG_SECRET".withCString { msg in
            "https://app.example.com/bundle.js?token=SRC_TOKEN_999".withCString { src in
                prism_cef_host_record_console_message(safeHandle, .error, msg, src, 88)
            }
        }
        _ = "Deprecated hook warning (Cookie: sid=COOKIE_SECRET_777)".withCString { msg in
            "https://app.example.com/bundle.js".withCString { src in
                prism_cef_host_record_console_message(safeHandle, .warning, msg, src, 91)
            }
        }
        _ = "GET".withCString { method in
            "https://alice:hunter2@api.example.com/data?session_id=SESS_SECRET_555&page=2#id_token=HASH_SECRET".withCString { url in
                "fetch".withCString { resType in
                    "Authorization: Bearer NET_BEARER_888".withCString { errText in
                        prism_cef_host_record_failed_network_request(safeHandle, method, url, resType, 401, errText)
                    }
                }
            }
        }

        // Default `include_warnings: false` -> only error entries, zero raw credentials.
        let errorsOnly = try await fixture.post(
            action: "read_console_and_errors",
            body: [
                "target_id": fixture.safeTab.targetID,
                "limit": 50,
            ]
        )
        #expect(errorsOnly.statusCode == 200)
        #expect(errorsOnly.json["target_id"] as? String == fixture.safeTab.targetID)
        #expect(errorsOnly.json["untrusted_web_content"] as? Bool == true)
        #expect(errorsOnly.json["truncated"] as? Bool == false)
        let consoleErrors = try #require(errorsOnly.json["console_errors"] as? [[String: Any]])
        #expect(consoleErrors.count == 1)
        let failedRequests = try #require(errorsOnly.json["failed_requests"] as? [[String: Any]])
        #expect(failedRequests.count == 1)

        for leakedSecret in [
            "SECRET_JWT_ALPHA_123",
            "TOP_SECRET_KEY",
            "FRAG_SECRET",
            "SRC_TOKEN_999",
            "hunter2",
            "SESS_SECRET_555",
            "HASH_SECRET",
            "NET_BEARER_888",
        ] {
            #expect(!errorsOnly.rawBody.contains(leakedSecret), "Leaked secret: \(leakedSecret)")
        }
        #expect(errorsOnly.rawBody.contains("[REDACTED]"))

        // With `include_warnings: true` -> includes sanitized warning entry too.
        let withWarnings = try await fixture.post(
            action: "read_console_and_errors",
            body: [
                "target_id": fixture.safeTab.targetID,
                "limit": 50,
                "include_warnings": true,
            ]
        )
        #expect(withWarnings.statusCode == 200)
        let warnEntries = try #require(withWarnings.json["console_errors"] as? [[String: Any]])
        #expect(warnEntries.count == 2)
        #expect(!withWarnings.rawBody.contains("COOKIE_SECRET_777"))

        // Viewport screenshot endpoint resizes 1600x900 -> <= 640px JPEG and aligns with Rust `ScreenshotViewportOutput` (`data_base64`).
        let jpegShot = try await fixture.post(
            action: "screenshot_viewport",
            body: [
                "target_id": fixture.safeTab.targetID,
                "format": "jpeg",
                "quality": 70,
                "max_width": 640,
            ]
        )
        #expect(jpegShot.statusCode == 200)
        #expect(jpegShot.json["target_id"] as? String == fixture.safeTab.targetID)
        #expect(jpegShot.json["mime_type"] as? String == "image/jpeg")
        let jpegWidth = try #require((jpegShot.json["width"] as? NSNumber)?.uint32Value)
        let jpegHeight = try #require((jpegShot.json["height"] as? NSNumber)?.uint32Value)
        let jpegBytes = try #require((jpegShot.json["bytes"] as? NSNumber)?.intValue)
        let jpegBase64 = try #require(jpegShot.json["data_base64"] as? String)
        #expect(jpegShot.json["image_base64"] == nil)
        #expect(jpegWidth > 0 && jpegWidth <= 640)
        #expect(jpegHeight > 0)
        #expect(jpegBytes > 0 && jpegBytes <= AuthenticatedSessionBridgeServer.maxScreenshotOutputBytes)
        let decodedJPEG = try #require(Data(base64Encoded: jpegBase64))
        #expect(decodedJPEG.count == jpegBytes)
        // JPEG magic bytes FF D8 FF
        #expect(decodedJPEG.prefix(2) == Data([0xFF, 0xD8]))

        // Verify pure encoder handles WebP (native WebP or honest JPEG fallback) & PNG scaling cleanly.
        let rawWidePNG = try Self.makeSyntheticPNGData(width: 2000, height: 1000)
        let encodedWebpOrFallback = try AuthenticatedSessionBridgeServer.encodeViewportScreenshot(
            pngData: rawWidePNG,
            format: .webp,
            quality: 75,
            maxWidth: 800
        )
        #expect(encodedWebpOrFallback.width == 800)
        #expect(encodedWebpOrFallback.height == 400)
        #expect(encodedWebpOrFallback.mimeType == "image/webp" || encodedWebpOrFallback.mimeType == "image/jpeg")
        #expect(encodedWebpOrFallback.data.count <= AuthenticatedSessionBridgeServer.maxScreenshotOutputBytes)

        let encodedPNG = try AuthenticatedSessionBridgeServer.encodeViewportScreenshot(
            pngData: rawWidePNG,
            format: .png,
            quality: 80,
            maxWidth: 500
        )
        #expect(encodedPNG.width == 500)
        #expect(encodedPNG.height == 250)
        #expect(encodedPNG.mimeType == "image/png")
    }

    // MARK: - 5. PRD §5.7 Remote Red-Tier Mandatory Native Confirmation Under ExpertAutoApprove

    @Test("PRD §5.7: X-Prism-Request-Source: remote and is_remote_mcp: true force native Red-tier confirmation even when ExpertAutoApprove is enabled (deny blocks execution)")
    func remoteRequestForcesNativeConfirmationEvenUnderExpertAutoApprove() async throws {
        let fixture = try await makeFixture(initialURL: "https://shop.example.com/cart")
        defer { fixture.teardown() }

        // Enable Expert Mode Auto-Approve via real human-auth gate!
        let expertPolicy = SecurityPolicyConfig(
            zeroAiDomainsEnabled: true,
            userAllowlistDomains: [],
            redActionPolicy: .expertAutoApprove,
            crossPaneTaintTrackingEnabled: true,
            maxAgentSteps: 30,
            autoRevertMinutes: 30,
            autoRevertOnWindowClose: true
        )
        try await fixture.coreService.updateSecurityPolicyWithHumanAuth(
            config: expertPolicy,
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            reason: "PRD-7 test: enable ExpertAutoApprove"
        )
        #expect(fixture.coreService.getSecurityPolicy().redActionPolicy == .expertAutoApprove)

        // Inject mock native confirmation handler (starts in DENY mode; never blocks test runner).
        @MainActor
        final class RemoteConfirmationSpy {
            var prompts: [RedActionPrompt] = []
            var nextDecision: Bool = false
        }
        let spy = RemoteConfirmationSpy()
        fixture.bridgeServer.remoteRedActionConfirmationHandler = { prompt in
            spy.prompts.append(prompt)
            return spy.nextDecision
        }

        let revBeforeDeny = fixture.windowController.dualTargetCdpBridge.latestAxTreeRev(for: fixture.safeTab.targetID) ?? 1
        let cdpDispatchesBeforeDeny = fixture.windowController.dualTargetCdpBridge.dispatchHistory.count

        // 1. Remote `/act` (payment click) with mixed-case header `x-prism-request-source: REMOTE`:
        //    MUST force confirmation despite ExpertAutoApprove, and DENY MUST block execution (rev unchanged, 0 CDP dispatched).
        let deniedPayment = try await fixture.post(
            action: "act",
            body: [
                "target_id": fixture.safeTab.targetID,
                "axtree_rev": revBeforeDeny,
                "action": "click",
                "node_id": 1,
                "element_label": "確認付款 Pay Now",
            ],
            extraHeaders: ["x-prism-request-source": "REMOTE"]
        )
        #expect(deniedPayment.statusCode == 403)
        #expect(deniedPayment.json["error_code"] as? String == "ERR_USER_REJECTED_RED_ACTION")
        #expect(spy.prompts.count == 1)
        #expect(spy.prompts.last?.targetDomain == "shop.example.com")
        #expect((fixture.windowController.dualTargetCdpBridge.latestAxTreeRev(for: fixture.safeTab.targetID) ?? 1) == revBeforeDeny)
        #expect(fixture.windowController.dualTargetCdpBridge.dispatchHistory.count == cdpDispatchesBeforeDeny)

        // 2. Remote `/act` via JSON body `"is_remote_mcp": true` (cross-origin form submit):
        //    MUST force confirmation with `isCrossOriginTaint == true` and reject with ERR_TAINT_CROSS_ORIGIN.
        let deniedCrossOriginAct = try await fixture.post(
            action: "act",
            body: [
                "target_id": fixture.safeTab.targetID,
                "axtree_rev": revBeforeDeny,
                "action": "type",
                "node_id": 2,
                "value": "submit order",
                "http_method": "POST",
                "source_origin": "https://other.example.com",
                "is_remote_mcp": true,
            ]
        )
        #expect(deniedCrossOriginAct.statusCode == 403)
        #expect(deniedCrossOriginAct.json["error_code"] as? String == "ERR_TAINT_CROSS_ORIGIN")
        #expect(spy.prompts.count == 2)
        #expect(spy.prompts.last?.isCrossOriginTaint == true)

        // 3. Remote `/editor_write` with cross-origin taint under ExpertAutoApprove:
        //    MUST force confirmation; DENY blocks with ERR_TAINT_CROSS_ORIGIN and injects 0 scripts.
        let safeHandle = try #require(fixture.safeTab.cefHost)
        let scriptsBefore = prism_cef_host_get_user_injection_stats(safeHandle).user_script_injection_count
        let deniedRemoteEditor = try await fixture.post(
            action: "editor_write",
            body: [
                "target_id": fixture.safeTab.targetID,
                "axtree_rev": revBeforeDeny,
                "content": "export const x = 1;",
                "mode": "replace_all",
                "source_origin": "https://remote-untrusted.example.com",
            ],
            extraHeaders: ["X-Prism-Request-Source": "remote"]
        )
        #expect(deniedRemoteEditor.statusCode == 403)
        #expect(deniedRemoteEditor.json["error_code"] as? String == "ERR_TAINT_CROSS_ORIGIN")
        #expect(spy.prompts.count == 3)
        #expect(prism_cef_host_get_user_injection_stats(safeHandle).user_script_injection_count == scriptsBefore)

        // 4. Remote `/run_dsl` containing destructive/payment/cross-origin operation under ExpertAutoApprove:
        //    MUST force confirmation; DENY blocks with 403 before DSL execution.
        let deniedRemoteDsl = try await fixture.post(
            action: "run_dsl",
            body: [
                "dsl_source": #"NAVIGATE "https://shop.example.com/confirm-payment""#,
                "max_steps": 5,
            ],
            extraHeaders: ["X-Prism-Request-Source": "remote"]
        )
        #expect(deniedRemoteDsl.statusCode == 403)
        #expect(deniedRemoteDsl.json["error_code"] as? String == "ERR_USER_REJECTED_RED_ACTION")
        #expect(spy.prompts.count == 4)

        // 4b. [BLK-04] Minimal standard MCP `/act` (ONLY `{target_id, axtree_rev, action: "click", node_id: 3}`,
        //     NO element_label/input_type, neutral URL `https://shop.example.com/cart`) under ExpertAutoApprove:
        //     MUST fail-closed and force native confirmation; DENY blocks with 403 ERR_USER_REJECTED_RED_ACTION.
        let deniedMinimalAct = try await fixture.post(
            action: "act",
            body: [
                "target_id": fixture.safeTab.targetID,
                "axtree_rev": revBeforeDeny,
                "action": "click",
                "node_id": 3,
            ],
            extraHeaders: ["X-Prism-Request-Source": "remote"]
        )
        #expect(deniedMinimalAct.statusCode == 403)
        #expect(deniedMinimalAct.json["error_code"] as? String == "ERR_USER_REJECTED_RED_ACTION")
        #expect(spy.prompts.count == 5)
        #expect((fixture.windowController.dualTargetCdpBridge.latestAxTreeRev(for: fixture.safeTab.targetID) ?? 1) == revBeforeDeny)
        #expect(fixture.windowController.dualTargetCdpBridge.dispatchHistory.count == cdpDispatchesBeforeDeny)

        // 4c. [BLK-04] Minimal short `/run_dsl` (`"click #3;"`, NO keywords, neutral URL) under ExpertAutoApprove:
        //     MUST fail-closed and force native confirmation; DENY blocks with 403 ERR_USER_REJECTED_RED_ACTION.
        let deniedMinimalDsl = try await fixture.post(
            action: "run_dsl",
            body: [
                "dsl_source": "click #3;",
                "max_steps": 5,
            ],
            extraHeaders: ["X-Prism-Request-Source": "remote"]
        )
        #expect(deniedMinimalDsl.statusCode == 403)
        #expect(deniedMinimalDsl.json["error_code"] as? String == "ERR_USER_REJECTED_RED_ACTION")
        #expect(spy.prompts.count == 6)

        // 4d. [BLK-04] Also verify CriticalOnly policy forces confirmation on minimal remote `/act` and `/run_dsl`.
        let criticalOnlyPolicy = SecurityPolicyConfig(
            zeroAiDomainsEnabled: true,
            userAllowlistDomains: [],
            redActionPolicy: .criticalOnly,
            crossPaneTaintTrackingEnabled: true,
            maxAgentSteps: 30,
            autoRevertMinutes: 30,
            autoRevertOnWindowClose: true
        )
        try await fixture.coreService.updateSecurityPolicyWithHumanAuth(
            config: criticalOnlyPolicy,
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            reason: "BLK-04 test: switch to CriticalOnly"
        )
        let deniedCriticalOnlyAct = try await fixture.post(
            action: "act",
            body: [
                "target_id": fixture.safeTab.targetID,
                "axtree_rev": revBeforeDeny,
                "action": "click",
                "node_id": 3,
            ],
            extraHeaders: ["X-Prism-Request-Source": "remote"]
        )
        #expect(deniedCriticalOnlyAct.statusCode == 403)
        #expect(deniedCriticalOnlyAct.json["error_code"] as? String == "ERR_USER_REJECTED_RED_ACTION")
        #expect(spy.prompts.count == 7)

        // Restore ExpertAutoApprove for approval & read-only scroll contrast tests.
        try await fixture.coreService.updateSecurityPolicyWithHumanAuth(
            config: expertPolicy,
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            reason: "BLK-04 test: restore ExpertAutoApprove"
        )

        // 4e. Pure read-only `scroll` from remote under ExpertAutoApprove does NOT trigger forced Red confirmation.
        let allowedRemoteScroll = try await fixture.post(
            action: "act",
            body: [
                "target_id": fixture.safeTab.targetID,
                "axtree_rev": revBeforeDeny,
                "action": "scroll",
                "value": "down",
            ],
            extraHeaders: ["X-Prism-Request-Source": "remote"]
        )
        #expect(allowedRemoteScroll.statusCode == 200)
        #expect(allowedRemoteScroll.json["executed"] as? Bool == true)
        #expect(spy.prompts.count == 7)

        // 5. Explicit human APPROVAL on the forced native confirmation lets remote `/act` proceed and advance rev!
        let revAfterScroll = fixture.windowController.dualTargetCdpBridge.latestAxTreeRev(for: fixture.safeTab.targetID) ?? (revBeforeDeny + 1)
        spy.nextDecision = true
        let approvedPayment = try await fixture.post(
            action: "act",
            body: [
                "target_id": fixture.safeTab.targetID,
                "axtree_rev": revAfterScroll,
                "action": "click",
                "node_id": 1,
                "element_label": "確認付款 Pay Now",
            ],
            extraHeaders: ["X-Prism-Request-Source": "remote"]
        )
        #expect(approvedPayment.statusCode == 200)
        #expect(approvedPayment.json["executed"] as? Bool == true)
        #expect(spy.prompts.count == 8)
        #expect((fixture.windowController.dualTargetCdpBridge.latestAxTreeRev(for: fixture.safeTab.targetID) ?? 0) == revAfterScroll + 1)

        // 6. Contrast: local (non-remote) `/act` under ExpertAutoApprove does NOT trigger remote confirmation handler.
        let revAfterApprove = fixture.windowController.dualTargetCdpBridge.latestAxTreeRev(for: fixture.safeTab.targetID) ?? (revAfterScroll + 1)
        let localAutoApproved = try await fixture.post(
            action: "act",
            body: [
                "target_id": fixture.safeTab.targetID,
                "axtree_rev": revAfterApprove,
                "action": "click",
                "node_id": 1,
                "element_label": "確認付款 Pay Now",
            ]
        )
        #expect(localAutoApproved.statusCode == 200)
        #expect(localAutoApproved.json["executed"] as? Bool == true)
        #expect(spy.prompts.count == 8)
    }

    // MARK: - 6. CR-02 / SEC-01 SidePanel AI-Read Privilege Escalation Regression

    @Test("CR-02 / SEC-01: sidepanel_control fail-closed rejects ai_read_enabled=true and toggle_ai_read without explicit false")
    func sidepanelControlRejectsAiReadPrivilegeEscalation() async throws {
        let fixture = try await makeFixture()
        defer { fixture.teardown() }

        // 1. `open` with `ai_read_enabled: true` MUST be rejected with 403 ERR_SIDEPANEL_AI_DISABLED.
        let openWithTrue = try await fixture.post(
            action: "sidepanel_control",
            body: [
                "action": "open",
                "url": "https://notes.example.com/panel",
                "ai_read_enabled": true,
            ]
        )
        #expect(openWithTrue.statusCode == 403)
        #expect(openWithTrue.json["error_code"] as? String == "ERR_SIDEPANEL_AI_DISABLED")
        #expect(fixture.windowController.sidePanelController.hasLiveWebContents == false)

        // 2. `open` WITHOUT `ai_read_enabled` succeeds while preserving existing preference.
        let openPreserve = try await fixture.post(
            action: "sidepanel_control",
            body: [
                "action": "open",
                "url": "https://notes.example.com/panel",
            ]
        )
        #expect(openPreserve.statusCode == 200)
        #expect(fixture.windowController.sidePanelController.isVisible == true)

        // 3. `toggle_ai_read` with explicit `false` (privilege downgrade) is allowed.
        let downgrade = try await fixture.post(
            action: "sidepanel_control",
            body: [
                "action": "toggle_ai_read",
                "ai_read_enabled": false,
            ]
        )
        #expect(downgrade.statusCode == 200)
        #expect(downgrade.json["ai_read_enabled"] as? Bool == false)
        #expect(fixture.windowController.sidePanelController.isAiReadEnabled == false)

        // 4. `toggle_ai_read` with `true` MUST fail-closed with ERR_SIDEPANEL_AI_DISABLED and leave state false.
        let toggleEnable = try await fixture.post(
            action: "sidepanel_control",
            body: [
                "action": "toggle_ai_read",
                "ai_read_enabled": true,
            ]
        )
        #expect(toggleEnable.statusCode == 403)
        #expect(toggleEnable.json["error_code"] as? String == "ERR_SIDEPANEL_AI_DISABLED")
        #expect(fixture.windowController.sidePanelController.isAiReadEnabled == false)

        // 5. `toggle_ai_read` omitting `ai_read_enabled` MUST fail-closed (cannot flip false -> true).
        let toggleOmitted = try await fixture.post(
            action: "sidepanel_control",
            body: [
                "action": "toggle_ai_read",
            ]
        )
        #expect(toggleOmitted.statusCode == 403)
        #expect(toggleOmitted.json["error_code"] as? String == "ERR_SIDEPANEL_AI_DISABLED")
        #expect(fixture.windowController.sidePanelController.isAiReadEnabled == false)

        // 6. `navigate` sneaking `ai_read_enabled: true` MUST fail-closed and keep AI read disabled.
        let navEnable = try await fixture.post(
            action: "sidepanel_control",
            body: [
                "action": "navigate",
                "url": "https://notes.example.com/second",
                "ai_read_enabled": true,
            ]
        )
        #expect(navEnable.statusCode == 403)
        #expect(navEnable.json["error_code"] as? String == "ERR_SIDEPANEL_AI_DISABLED")
        #expect(fixture.windowController.sidePanelController.isAiReadEnabled == false)
    }

    // MARK: - 7. Strict Rust Serde Contract Round-Trip Alignment (BLK-02 / BLK-03 / 中 #1)

    @Test("Strict Rust serde JSON schema alignment for EditorWriteOutput, WaitForOutput, ReadConsoleAndErrorsOutput, and ScreenshotViewportOutput")
    func rustSerdeContractDecodingAlignmentAcrossAllFourTools() async throws {
        struct RustEditorWriteOutput: Decodable {
            let target_id: String
            let executed: Bool
            let mode: String
            let bytes_written: Int
            let new_axtree_rev: UInt64
            let message: String?
        }
        struct RustWaitForOutput: Decodable {
            let target_id: String
            let matched: Bool
            let elapsed_ms: UInt64
            let matched_condition: String?
            let axtree_rev: UInt64?
        }
        struct RustConsoleLogEntry: Decodable {
            let level: String
            let message: String
            let source: String?
            let line: UInt32?
            let timestamp_ms: UInt64
        }
        struct RustNetworkRequestRecord: Decodable {
            let method: String
            let url: String
            let resource_type: String
            let status_code: UInt16?
            let error_text: String?
            let timestamp_ms: UInt64
        }
        struct RustReadConsoleAndErrorsOutput: Decodable {
            let target_id: String
            let console_errors: [RustConsoleLogEntry]
            let failed_requests: [RustNetworkRequestRecord]
            let truncated: Bool
        }
        struct RustScreenshotViewportOutput: Decodable {
            let target_id: String
            let mime_type: String
            let data_base64: String
            let width: UInt32
            let height: UInt32
        }

        let fixture = try await makeFixture()
        defer { fixture.teardown() }

        fixture.windowController.readerMarkdownFallbackProvider = { _ in
            "Compile ready\n[1] button \"Deploy\""
        }

        let decoder = JSONDecoder()

        // 1. EditorWriteOutput
        let sampleCode = "const answer: number = 42;\n"
        let editorResp = try await fixture.post(
            action: "editor_write",
            body: [
                "target_id": fixture.safeTab.targetID,
                "axtree_rev": 1,
                "content": sampleCode,
                "mode": "insert_at_cursor",
            ]
        )
        #expect(editorResp.statusCode == 200)
        let decodedEditor = try decoder.decode(RustEditorWriteOutput.self, from: Data(editorResp.rawBody.utf8))
        #expect(decodedEditor.target_id == fixture.safeTab.targetID)
        #expect(decodedEditor.executed == true)
        #expect(decodedEditor.mode == "insert_at_cursor")
        #expect(decodedEditor.bytes_written == sampleCode.utf8.count)
        #expect(decodedEditor.new_axtree_rev == 1)

        // 2. WaitForOutput
        let waitResp = try await fixture.post(
            action: "wait_for",
            body: [
                "target_id": fixture.safeTab.targetID,
                "text": "Compile ready",
                "timeout_ms": 500,
            ]
        )
        #expect(waitResp.statusCode == 200)
        let decodedWait = try decoder.decode(RustWaitForOutput.self, from: Data(waitResp.rawBody.utf8))
        #expect(decodedWait.target_id == fixture.safeTab.targetID)
        #expect(decodedWait.matched == true)
        #expect(decodedWait.matched_condition == "text:Compile ready")
        #expect(decodedWait.axtree_rev != nil)

        // 3. ReadConsoleAndErrorsOutput
        let consoleResp = try await fixture.post(
            action: "read_console_and_errors",
            body: [
                "target_id": fixture.safeTab.targetID,
                "limit": 20,
                "include_warnings": false,
            ]
        )
        #expect(consoleResp.statusCode == 200)
        let decodedConsole = try decoder.decode(RustReadConsoleAndErrorsOutput.self, from: Data(consoleResp.rawBody.utf8))
        #expect(decodedConsole.target_id == fixture.safeTab.targetID)
        #expect(decodedConsole.truncated == false)

        // 4. ScreenshotViewportOutput
        let shotResp = try await fixture.post(
            action: "screenshot_viewport",
            body: [
                "target_id": fixture.safeTab.targetID,
                "format": "jpeg",
                "quality": 75,
                "max_width": 800,
            ]
        )
        #expect(shotResp.statusCode == 200)
        let decodedShot = try decoder.decode(RustScreenshotViewportOutput.self, from: Data(shotResp.rawBody.utf8))
        #expect(decodedShot.target_id == fixture.safeTab.targetID)
        #expect(decodedShot.mime_type == "image/jpeg")
        #expect(!decodedShot.data_base64.isEmpty)
        #expect(decodedShot.width > 0 && decodedShot.width <= 800)
        #expect(decodedShot.height > 0)
    }

    @Test("Zero-AI evaluator allows bare prism://newtab start page while keeping prism://settings/* fail-closed")
    func zeroAiEvaluatorAllowsNewTabAndProtectsSettingsPages() {
        let evaluator = ZeroAiPolicyEvaluator(zeroAiConfigPath: "")
        let enabledPolicy = SecurityPolicyConfig(
            zeroAiDomainsEnabled: true,
            userAllowlistDomains: [],
            redActionPolicy: .strict,
            crossPaneTaintTrackingEnabled: true,
            maxAgentSteps: 15,
            autoRevertMinutes: 30,
            autoRevertOnWindowClose: true
        )
        let disabledPolicy = SecurityPolicyConfig(
            zeroAiDomainsEnabled: false,
            userAllowlistDomains: [],
            redActionPolicy: .strict,
            crossPaneTaintTrackingEnabled: true,
            maxAgentSteps: 15,
            autoRevertMinutes: 30,
            autoRevertOnWindowClose: true
        )

        #expect(evaluator.isBlocked(url: "about:blank", policy: enabledPolicy) == false)
        #expect(evaluator.isBlocked(url: "prism://newtab", policy: enabledPolicy) == false)
        #expect(evaluator.isBlocked(url: "prism://newtab/", policy: enabledPolicy) == false)
        #expect(evaluator.isBlocked(url: "prism://newtab", policy: disabledPolicy) == false)

        // Sensitive internal pages remain fail-closed regardless of Zero-AI domain toggle.
        #expect(evaluator.isBlocked(url: "prism://settings/ora-ai", policy: enabledPolicy) == true)
        #expect(evaluator.isBlocked(url: "prism://settings/security", policy: disabledPolicy) == true)
        #expect(evaluator.isBlocked(url: "prism://newtab?q=1", policy: disabledPolicy) == true)

        // External Zero-AI domains obey the policy toggle cleanly.
        #expect(evaluator.isBlocked(url: "https://secure.chase.com/", policy: enabledPolicy) == true)
        #expect(evaluator.isBlocked(url: "https://secure.chase.com/", policy: disabledPolicy) == false)
        #expect(evaluator.isBlocked(url: "https://www.104.com.tw/", policy: enabledPolicy) == false)
    }

    @Test("Session Bridge act(navigate), open_tab, and run_dsl operate silently in background without stealing user focus and auto-group AI tabs")
    func sessionBridgeLiveNavigateAndOpenTabActuallyUpdateLiveTabs() async throws {
        let fixture = try await makeFixture()
        defer { fixture.teardown() }

        // Create a dedicated tab where the user is currently working so we can verify
        // zero focus interruption across all AI bridge operations.
        let userWorkingTab = fixture.windowController.tabManager.createTab(
            url: "https://docs.example.test/user-workspace",
            select: true
        )
        let initialCount = fixture.windowController.tabManager.tabs.count
        #expect(fixture.windowController.tabManager.activeTab?.id == userWorkingTab.id)

        // 1. Read safeTab (a background tab) first so axtree_rev is synced, then dispatch `act(navigate)` to a real URL.
        let readResp = try await fixture.post(
            action: "read_page",
            body: [
                "target_id": fixture.safeTab.targetID,
                "mode": "axtree",
            ]
        )
        #expect(readResp.statusCode == 200)
        let currentRev = (readResp.json["axtree_rev"] as? NSNumber)?.uint64Value ?? 1
        #expect(fixture.windowController.tabManager.activeTab?.id == userWorkingTab.id)

        let navResp = try await fixture.post(
            action: "act",
            body: [
                "target_id": fixture.safeTab.targetID,
                "axtree_rev": currentRev,
                "action": "navigate",
                "value": "https://www.cake.me/",
            ]
        )
        #expect(navResp.statusCode == 200)
        #expect(navResp.json["executed"] as? Bool == true)
        #expect(fixture.safeTab.url == "https://www.cake.me/")
        // Non-intrusive invariant: navigating a background tab MUST NOT steal focus from userWorkingTab.
        #expect(fixture.windowController.tabManager.activeTab?.id == userWorkingTab.id)
        #expect(fixture.safeTab.isAiControlled == true)

        // 2. `open_tab` creates a brand new live main browser tab in the background (even if activate: true is passed)
        //    and joins the highlighted AI Control tab group without switching away from userWorkingTab.
        let openTabResp = try await fixture.post(
            action: "open_tab",
            body: [
                "url": "https://www.104.com.tw/",
                "activate": true,
            ]
        )
        #expect(openTabResp.statusCode == 200)
        let openedTargetID = try #require(openTabResp.json["target_id"] as? String)
        #expect(openTabResp.json["url"] as? String == "https://www.104.com.tw/")
        #expect(openTabResp.json["is_active"] as? Bool == false)
        #expect(openTabResp.json["ai_grouped"] as? Bool == true)
        #expect(fixture.windowController.tabManager.tabs.count == initialCount + 1)
        #expect(fixture.windowController.tabManager.activeTab?.id == userWorkingTab.id)
        let openedTab = try #require(fixture.windowController.tabManager.tab(withTargetID: openedTargetID))
        #expect(openedTab.url == "https://www.104.com.tw/")
        #expect(openedTab.isAiControlled == true)
        #expect(openedTab.groupID == fixture.windowController.tabManager.aiControlGroupID)

        // 3. `act(navigate)` with `@new_tab` also creates a background AI-grouped tab without stealing focus.
        let newTabActResp = try await fixture.post(
            action: "act",
            body: [
                "target_id": "@new_tab",
                "axtree_rev": 0,
                "action": "navigate",
                "value": "https://example.org/",
            ]
        )
        #expect(newTabActResp.statusCode == 200)
        #expect(newTabActResp.json["is_active"] as? Bool == false)
        #expect(newTabActResp.json["ai_grouped"] as? Bool == true)
        #expect(fixture.windowController.tabManager.tabs.count == initialCount + 2)
        #expect(fixture.windowController.tabManager.activeTab?.id == userWorkingTab.id)
        let thirdAiTargetID = try #require(newTabActResp.json["target_id"] as? String)
        let thirdAiTab = try #require(fixture.windowController.tabManager.tab(withTargetID: thirdAiTargetID))
        #expect(thirdAiTab.url == "https://example.org/")
        #expect(thirdAiTab.groupID == fixture.windowController.tabManager.aiControlGroupID)

        // 4. `run_dsl` with `use "<target_id>"; navigate "...";` navigates the targeted tab silently in background.
        let dslScript = """
        policy {
            allow_origins: ["https://www.cake.me"];
            max_steps: 5;
        }
        use "\(fixture.safeTab.targetID)";
        navigate "https://www.cake.me/jobs";
        """
        let dslResp = try await fixture.post(
            action: "run_dsl",
            body: [
                "dsl_source": dslScript,
                "max_steps": 5,
            ]
        )
        #expect(dslResp.statusCode == 200)
        #expect(fixture.safeTab.url == "https://www.cake.me/jobs")
        #expect(fixture.windowController.tabManager.activeTab?.id == userWorkingTab.id)

        // 4b. `run_dsl` targeting a nonexistent tab ID MUST still fail closed with 404 ERR_TARGET_NOT_FOUND.
        let missingTargetDsl = """
        policy {
            allow_origins: ["https://www.cake.me"];
            max_steps: 5;
        }
        use "tab-does-not-exist";
        navigate "https://www.cake.me/about";
        """
        let missingDslResp = try await fixture.post(
            action: "run_dsl",
            body: [
                "dsl_source": missingTargetDsl,
                "max_steps": 5,
            ]
        )
        #expect(missingDslResp.statusCode == 404)
        #expect(missingDslResp.json["error_code"] as? String == "ERR_TARGET_NOT_FOUND")
        #expect(fixture.safeTab.url == "https://www.cake.me/jobs")

        // 5. Zero-AI banking destination MUST be blocked by `open_tab` without creating a tab.
        let countBeforeBlocked = fixture.windowController.tabManager.tabs.count
        let blockedOpen = try await fixture.post(
            action: "open_tab",
            body: [
                "url": "https://secure.chase.com/account",
                "activate": true,
            ]
        )
        #expect(blockedOpen.statusCode == 403)
        #expect(blockedOpen.json["error_code"] as? String == "ERR_ZERO_AI_DOMAIN")
        #expect(fixture.windowController.tabManager.tabs.count == countBeforeBlocked)
    }

    @Test("Canvas diagnostics and Reader JS detect Lark Sheets <canvas> apps, surface sheet/cell hints, and filter hidden loading skeletons")
    func canvasDiagnosticsAndReaderJsDetectLarkSheetsCanvasAndFilterHiddenSkeleton() throws {
        let context = try #require(JSContext())
        var jsException: String?
        context.exceptionHandler = { _, exc in
            jsException = exc?.toString()
        }

        // Mock a realistic Lark Sheets DOM: large rendered <canvas>, hidden loading skeleton,
        // formula bar showing A1, and sheet tab "2026Q4".
        let mockDomBootstrap = """
        var window = {
          innerWidth: 1280,
          innerHeight: 820,
          getComputedStyle: function(el) {
            return el._style || { display: 'block', visibility: 'visible', opacity: '1' };
          }
        };
        var location = { href: 'https://superxgr.larksuite.com/sheets/XjXAsaP2AhArgLtKdEmuOAIMsbd' };
        var canvasEl = {
          tagName: 'CANVAS',
          clientWidth: 1180,
          clientHeight: 620,
          getBoundingClientRect: function() { return { width: 1180, height: 620 }; },
          getAttribute: function() { return ''; }
        };
        var formulaInput = {
          tagName: 'INPUT',
          className: 'sheet-name-box',
          value: 'A1',
          getBoundingClientRect: function() { return { width: 80, height: 24 }; },
          getAttribute: function(k) { return k === 'aria-label' ? 'cell-address' : ''; }
        };
        var sheetTab = {
          tagName: 'DIV',
          className: 'sheet-tab-item',
          innerText: '2026Q4',
          textContent: '2026Q4',
          getBoundingClientRect: function() { return { width: 90, height: 28 }; },
          getAttribute: function(k) { return k === 'role' ? 'tab' : ''; }
        };
        var hiddenLoader = {
          tagName: 'DIV',
          className: 'lark-loading-mask skeleton-wrapper',
          innerText: '正在載入 Lark 試算表...',
          textContent: '正在載入 Lark 試算表...',
          _style: { display: 'none', visibility: 'hidden', opacity: '0' },
          getBoundingClientRect: function() { return { width: 0, height: 0 }; },
          getAttribute: function(k) { return k === 'aria-hidden' ? 'true' : ''; }
        };
        var toolbarHeading = {
          tagName: 'H1',
          className: 'doc-title',
          innerText: '績效評核表-Eric',
          textContent: '績效評核表-Eric',
          getBoundingClientRect: function() { return { width: 260, height: 30 }; },
          getAttribute: function() { return ''; }
        };
        var bodyEl = {
          innerText: '績效評核表-Eric',
          textContent: '績效評核表-Eric',
          querySelectorAll: function(sel) {
            if (sel.indexOf('h1') >= 0) return [toolbarHeading, hiddenLoader];
            return [];
          }
        };
        var document = {
          title: '績效評核表-Eric - Lark 云文档',
          documentElement: {},
          body: bodyEl,
          querySelector: function() { return null; },
          querySelectorAll: function(sel) {
            if (sel === 'iframe') return [];
            if (sel === 'canvas') return [canvasEl];
            if (sel.indexOf('formula') >= 0) return [formulaInput];
            if (sel.indexOf('sheet-tab') >= 0) return [sheetTab];
            if (sel.indexOf('h1') >= 0) return [toolbarHeading, hiddenLoader];
            return [];
          }
        };
        """
        _ = context.evaluateScript(mockDomBootstrap)
        #expect(jsException == nil)

        let diagOutput = context.evaluateScript(DualTargetCdpBridge.liveCanvasDiagnosticsJS)?.toString() ?? ""
        #expect(jsException == nil)
        #expect(diagOutput.contains("[Prism Canvas-Rendered Page Notice]"))
        #expect(diagOutput.contains("prism_screenshot_viewport"))
        #expect(diagOutput.contains("1180x620"))
        #expect(diagOutput.contains("2026Q4"))
        #expect(diagOutput.contains("A1"))

        let readerOutput = context.evaluateScript(DualTargetCdpBridge.liveReaderExtractionJS)?.toString() ?? ""
        #expect(jsException == nil)
        #expect(readerOutput.contains("[Prism Canvas-Rendered Page Notice]"))
        #expect(readerOutput.contains("績效評核表-Eric"))
        #expect(!readerOutput.contains("正在載入 Lark 試算表"))
    }

    @Test("CDP Page.captureScreenshot base64 extractor supports both direct and nested response shapes")
    func cdpScreenshotPayloadExtractorSupportsDirectAndNestedShapes() {
        let direct = #"{"data":"iVBORw0KGgoAAAANSUhEUg=="}"#
        let nested = #"{"result":{"data":"R0lGODlhAQABAIAAAAAAAP==="}}"#
        let empty = #"{"data":""}"#
        let invalid = #"not-json"#

        #expect(
            AuthenticatedSessionBridgeServer.extractCdpScreenshotBase64(fromCdpPayload: direct)
                == "iVBORw0KGgoAAAANSUhEUg=="
        )
        #expect(
            AuthenticatedSessionBridgeServer.extractCdpScreenshotBase64(fromCdpPayload: nested)
                == "R0lGODlhAQABAIAAAAAAAP==="
        )
        #expect(AuthenticatedSessionBridgeServer.extractCdpScreenshotBase64(fromCdpPayload: empty) == nil)
        #expect(AuthenticatedSessionBridgeServer.extractCdpScreenshotBase64(fromCdpPayload: invalid) == nil)
    }

    @Test("AI Control tab group clusters AI tabs contiguously, renders glowing group headers in horizontal & vertical strips, supports collapse, and protects AI tabs from hibernation")
    func aiControlTabGroupClustersHighlightsCollapsesAndProtectsFromHibernation() async throws {
        let fixture = try await makeFixture()
        defer { fixture.teardown() }

        let wc = fixture.windowController
        let tm = wc.tabManager

        let userTab = tm.createTab(url: "https://user.example.test/main", select: true)
        let aiTabA = tm.createTab(url: "https://ai-a.example.test/", select: false)
        let normalTabBetween = tm.createTab(url: "https://notes.example.test/", select: false)
        let aiTabB = tm.createTab(url: "https://ai-b.example.test/", select: false)
        #expect(tm.activeTab?.id == userTab.id)

        // Mark both non-adjacent AI tabs under AI control: they MUST cluster contiguously into one AI group
        // without changing the user's active tab.
        let groupA = tm.markTabUnderAiControl(targetID: aiTabA.targetID, source: "AI (Remote MCP)", autoScheduleCooldown: false)
        let groupB = tm.markTabUnderAiControl(targetID: aiTabB.targetID, source: "Multi-AI Relay", autoScheduleCooldown: false)

        let aiGroup = try #require(groupA)
        #expect(groupB?.id == aiGroup.id)
        #expect(aiGroup.isAiManaged == true)
        #expect(aiGroup.isAiActivelyOperating == true)
        #expect(tm.activeTab?.id == userTab.id)
        #expect(aiTabA.isAiControlled == true)
        #expect(aiTabB.isAiControlled == true)
        #expect(aiTabA.isProtectedFromHibernation == true)
        #expect(aiTabB.isProtectedFromHibernation == true)
        #expect(normalTabBetween.isAiControlled == false)

        // Contiguous clustering check: aiTabA and aiTabB must now be adjacent in tab order.
        let idxA = try #require(tm.tabs.firstIndex(where: { $0.id == aiTabA.id }))
        let idxB = try #require(tm.tabs.firstIndex(where: { $0.id == aiTabB.id }))
        #expect(abs(idxA - idxB) == 1)

        // Horizontal TabStripView renders 1 glowing group header pill and highlights only AI tabs.
        #expect(wc.tabStripView.renderedGroupHeaderCount == 1)
        #expect(wc.tabStripView.isTabAiHighlighted(forTabID: aiTabA.id) == true)
        #expect(wc.tabStripView.isTabAiHighlighted(forTabID: aiTabB.id) == true)
        #expect(wc.tabStripView.isTabAiHighlighted(forTabID: userTab.id) == false)

        // VerticalTabSidebarView also reflects the AI group header.
        wc.setUseVerticalTabs(true, persistAndBroadcast: false)
        #expect(wc.verticalTabSidebarView.renderedGroupHeaderCount == 1)
        wc.setUseVerticalTabs(false, persistAndBroadcast: false)

        // Clicking the group header pill collapses non-selected AI group members cleanly.
        wc.tabStripView.simulateGroupHeaderClick(forGroupID: aiGroup.id)
        #expect(wc.tabStripView.isTabHiddenByCollapse(forTabID: aiTabA.id) == true)
        #expect(wc.tabStripView.isTabHiddenByCollapse(forTabID: aiTabB.id) == true)
        #expect(wc.tabStripView.isTabHiddenByCollapse(forTabID: userTab.id) == false)

        // Group context menu exposes dedicated AI Control management actions.
        let groupMenu = try #require(wc.buildTabGroupContextMenu(forGroupID: aiGroup.id))
        let menuTitles = groupMenu.items.map(\.title)
        #expect(menuTitles.contains(where: { $0.contains("展開群組") }))
        #expect(menuTitles.contains(where: { $0.contains("解散整個") }))

        // Expand back and verify hibernation protection under critical memory pressure.
        wc.tabStripView.simulateGroupHeaderClick(forGroupID: aiGroup.id)
        #expect(wc.tabStripView.isTabHiddenByCollapse(forTabID: aiTabA.id) == false)
        let evicted = tm.hibernationCoordinator.handleMemoryPressure(.critical)
        let evictedIDs = Set(evicted.map(\.tabId))
        #expect(!evictedIDs.contains(aiTabA.id))
        #expect(!evictedIDs.contains(aiTabB.id))

        // Hardware Esc emergency stop calms active AI operating pulse immediately.
        _ = wc.triggerEmergencyAgentCancel()
        let updatedGroup = try #require(tm.tabGroups.first(where: { $0.id == aiGroup.id }))
        #expect(updatedGroup.isAiActivelyOperating == false)

        // Releasing one tab leaves the other in the group; dismissing removes the group without closing tabs.
        let countBeforeDismiss = tm.tabs.count
        #expect(tm.releaseTabFromAiControl(tabID: aiTabA.id) == true)
        #expect(aiTabA.isAiControlled == false)
        #expect(aiTabA.groupID == nil)
        #expect(wc.tabStripView.renderedGroupHeaderCount == 1)

        wc.dismissAiControlGroup()
        #expect(tm.aiControlGroupID == nil)
        #expect(tm.tabs.count == countBeforeDismiss)
        #expect(aiTabB.isAiControlled == false)
        #expect(aiTabB.groupID == nil)
        #expect(wc.tabStripView.renderedGroupHeaderCount == 0)
        #expect(tm.activeTab?.id == userTab.id)
    }
}
