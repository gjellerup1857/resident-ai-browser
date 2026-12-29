import AppKit
import CefBridge
import Foundation
@testable import PrismAppCore
import PrismCoreService
import Testing

private final class AsyncCdpTransportMockBox: @unchecked Sendable {
    let handler: @Sendable (OpaquePointer, Int32, String) -> Void

    init(handler: @escaping @Sendable (OpaquePointer, Int32, String) -> Void) {
        self.handler = handler
    }
}

private let prismTestAsyncCdpTransportTrampoline: PrismCdpTransportCallback = {
    handle, _, messageID, methodPtr, _, rawCtx in
    guard let rawCtx else { return false }
    let box = Unmanaged<AsyncCdpTransportMockBox>.fromOpaque(rawCtx).takeUnretainedValue()
    let method = String(cString: methodPtr)
    box.handler(handle, messageID, method)
    return true
}

@Suite("Live Async readPage, Proprietary MP4 CEF & Shields Analytics Policy", .serialized)
struct LiveReadPageAndMediaCodecTests {
    // MARK: 1. Async Live CDP AXTree & Sparse-SPA Runtime.evaluate Enrichment

    @Test("readPageAsync awaits asynchronous CDP Accessibility.getFullAXTree and filters noise nodes")
    @MainActor
    func readPageAsyncAwaitsAsyncAxTreeResponse() async throws {
        let coreService = PrismCoreService(dataDir: ":memory:")
        let targetURL = "https://www.honhai.com/zh-tw"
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

        let asyncAxPayload = """
        {
          "nodes": [
            {"role": {"value": "RootWebArea"}, "name": {"value": "首頁 - 鴻海科技集團"}},
            {"ignored": true, "role": {"value": "generic"}, "name": {"value": "hidden-noise"}},
            {"role": {"value": "InlineTextBox"}, "name": {"value": "inline-dup"}},
            {"role": {"value": "heading"}, "name": {"value": "3+3+3 轉型策略與 AI 伺服器領導地位"}},
            {"role": {"value": "link"}, "name": {"value": "關於鴻海"}},
            {"role": {"value": "button"}, "name": {"value": "投資人關係"}}
          ]
        }
        """

        // Simulate live Chromium's asynchronous `OnDevToolsMethodResult("DevTools.MethodResult", message_id, ...)`.
        let transportBox = AsyncCdpTransportMockBox { h, msgID, _ in
            let hostAddr = UInt(bitPattern: h)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(35)) {
                guard let rawHost = OpaquePointer(bitPattern: hostAddr) else { return }
                "DevTools.MethodResult".withCString { mPtr in
                    asyncAxPayload.withCString { pPtr in
                        _ = prism_cef_host_deliver_cdp_response(rawHost, mPtr, msgID, true, pPtr, nil)
                    }
                }
            }
        }
        let retainedTransport = Unmanaged.passRetained(transportBox).toOpaque()
        prism_cef_host_register_cdp_transport_callback(host, prismTestAsyncCdpTransportTrampoline, retainedTransport)
        defer {
            prism_cef_host_register_cdp_transport_callback(host, nil, nil)
            Unmanaged<AsyncCdpTransportMockBox>.fromOpaque(retainedTransport).release()
        }

        let snapshot = DualTargetHostSnapshot(
            targetID: "tab-honhai",
            kind: .mainTab,
            url: targetURL,
            title: "首頁 - 鴻海科技集團",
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

        let response = try await bridge.readPageAsync(
            targetID: DualTargetConstants.activeTabTargetID,
            mode: .axTree,
            maxTokens: 2048,
            timeoutSeconds: 1.5
        )

        #expect(response.content.contains("3+3+3 轉型策略"))
        #expect(response.content.contains("關於鴻海"))
        #expect(response.content.contains("投資人關係"))
        #expect(!response.content.contains("hidden-noise"))
        #expect(!response.content.contains("inline-dup"))
        #expect(response.axtreeRev >= 2)
    }

    @Test("readPageAsync enriches sparse single-root AXTree via Runtime.evaluate DOM outline")
    @MainActor
    func readPageAsyncEnrichesSparseRootOnlyAxTreeViaRuntimeEvaluate() async throws {
        let coreService = PrismCoreService(dataDir: ":memory:")
        let targetURL = "https://www.honhai.com/zh-tw"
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

        let sparseAx = #"{"nodes":[{"role":{"value":"RootWebArea"},"name":{"value":"首頁 - 鴻海科技集團"}}]}"#
        let richOutline = ##"{"result":{"type":"string","value":"[1] document \"首頁 - 鴻海科技集團\" (https://www.honhai.com/zh-tw)\n[2] heading \"智慧製造・智慧電動車・智慧城市\"\n[3] link \"服務與產品\" (https://www.honhai.com/zh-tw/products)\n[4] link \"最新消息\" (https://www.honhai.com/zh-tw/press-center)"}}"##

        let transportBox = AsyncCdpTransportMockBox { h, msgID, method in
            let hostAddr = UInt(bitPattern: h)
            let payload = (method == "Accessibility.getFullAXTree") ? sparseAx : richOutline
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(30)) {
                guard let rawHost = OpaquePointer(bitPattern: hostAddr) else { return }
                "DevTools.MethodResult".withCString { mPtr in
                    payload.withCString { pPtr in
                        _ = prism_cef_host_deliver_cdp_response(rawHost, mPtr, msgID, true, pPtr, nil)
                    }
                }
            }
        }
        let retainedTransport = Unmanaged.passRetained(transportBox).toOpaque()
        prism_cef_host_register_cdp_transport_callback(host, prismTestAsyncCdpTransportTrampoline, retainedTransport)
        defer {
            prism_cef_host_register_cdp_transport_callback(host, nil, nil)
            Unmanaged<AsyncCdpTransportMockBox>.fromOpaque(retainedTransport).release()
        }

        let snapshot = DualTargetHostSnapshot(
            targetID: "tab-honhai-spa",
            kind: .mainTab,
            url: targetURL,
            title: "首頁 - 鴻海科技集團",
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

        let response = try await bridge.readPageAsync(
            targetID: DualTargetConstants.activeTabTargetID,
            mode: .axTree,
            maxTokens: 2048,
            timeoutSeconds: 1.5
        )

        #expect(response.content.contains("智慧製造・智慧電動車・智慧城市"))
        #expect(response.content.contains("服務與產品"))
        #expect(response.content.contains("最新消息"))
    }

    @Test("readPageAsync in reader mode extracts live Markdown body via Runtime.evaluate and blocks Zero-AI domains")
    @MainActor
    func readPageAsyncReaderModeAndZeroAiEnforcement() async throws {
        let coreService = PrismCoreService(dataDir: ":memory:")
        let targetURL = "https://www.honhai.com/zh-tw/about"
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

        let readerPayload = ##"{"result":{"type":"string","value":"# 關於鴻海\nURL: https://www.honhai.com/zh-tw/about\n\n鴻海科技集團成立於 1974 年，為全球領先的科技製造服務商。"}}"##

        let transportBox = AsyncCdpTransportMockBox { h, msgID, _ in
            let hostAddr = UInt(bitPattern: h)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(30)) {
                guard let rawHost = OpaquePointer(bitPattern: hostAddr) else { return }
                "DevTools.MethodResult".withCString { mPtr in
                    readerPayload.withCString { pPtr in
                        _ = prism_cef_host_deliver_cdp_response(rawHost, mPtr, msgID, true, pPtr, nil)
                    }
                }
            }
        }
        let retainedTransport = Unmanaged.passRetained(transportBox).toOpaque()
        prism_cef_host_register_cdp_transport_callback(host, prismTestAsyncCdpTransportTrampoline, retainedTransport)
        defer {
            prism_cef_host_register_cdp_transport_callback(host, nil, nil)
            Unmanaged<AsyncCdpTransportMockBox>.fromOpaque(retainedTransport).release()
        }

        let publicSnap = DualTargetHostSnapshot(
            targetID: "tab-reader",
            kind: .mainTab,
            url: targetURL,
            title: "關於鴻海",
            isActive: true,
            aiReadEnabled: true
        )
        let bankSnap = DualTargetHostSnapshot(
            targetID: "tab-bank",
            kind: .mainTab,
            url: "https://mybank.cathaybk.com.tw/login",
            title: "國泰世華網路銀行",
            isActive: false,
            aiReadEnabled: true
        )
        let provider = ClosureDualTargetHostProvider(
            activeMainTab: { publicSnap },
            sidePanel: { nil },
            allMainTabs: { [publicSnap, bankSnap] },
            cefHostHandle: { _ in host },
            activateTarget: { _ in true }
        )
        let bridge = DualTargetCdpBridge(coreService: coreService, hostProvider: provider)
        defer { bridge.detachHost(host) }

        let readerResp = try await bridge.readPageAsync(
            targetID: "tab-reader",
            mode: .reader,
            maxTokens: 2048,
            timeoutSeconds: 1.5
        )
        #expect(readerResp.content.contains("鴻海科技集團成立於 1974 年"))

        // Zero-AI banking tab MUST fail closed with 0 bytes read.
        do {
            _ = try await bridge.readPageAsync(targetID: "tab-bank", mode: .reader, timeoutSeconds: 0.5)
            Issue.record("Expected ZeroAiDomain error for banking tab")
        } catch let err as PrismError {
            if case .ZeroAiDomain = err {
                // expected
            } else {
                Issue.record("Unexpected PrismError: \(err)")
            }
        }
    }

    // MARK: 2. Proprietary-Codecs CEF 158 Manifest & Download Dry-Run Verification

    @Test("download-cef.sh --proprietary-codecs --dry-run resolves pinned CEF 158 H.264/AAC/MP4 build cleanly")
    func downloadCefProprietaryCodecsDryRunResolvesPinnedCef158() throws {
        let testFileUrl = URL(fileURLWithPath: #filePath)
        let macosRoot = testFileUrl
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let scriptPath = macosRoot.appendingPathComponent("scripts/download-cef.sh").path

        let process = Process()
        process.executableURL = URL(fileURLWithPath: scriptPath)
        process.arguments = ["--proprietary-codecs", "--dry-run"]
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        try process.run()
        process.waitUntilExit()

        let stdout = String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderr = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""

        #expect(process.terminationStatus == 0, "download-cef.sh --proprietary-codecs --dry-run failed: \(stderr)")
        #expect(stdout.contains("PROPRIETARY_CODECS=true"))
        #expect(stdout.contains("CEF_VERSION=158.0.7+g8900448+chromium-158.0.8127.108"))
        #expect(stdout.contains("SHA256=cdf694e055f7158de553ce39f71d65f69cba7f315092114ae72fa6dba66a72da"))
        #expect(stdout.contains("FRAMEWORK_SHA256=dd10fd941ef101913e6880fc6ac7a950aa6d04585f32a6bd33f2a9411958b8ac"))
    }

    // MARK: 3. Cross-Language Shields Verification: Matomo Allowed in Standard, Ads Still Blocked

    @Test("PrismCoreService Shields allows matomo.js in default Standard mode while still blocking ad networks")
    func shieldsAllowsMatomoInStandardModeAndStillBlocksAds() throws {
        let coreService = PrismCoreService(dataDir: ":memory:")
        let pageURL = "https://www.honhai.com/zh-tw"

        let matomoCloudDecision = coreService.evaluateNetworkRequest(
            requestUrl: "https://cdn.matomo.cloud/honhai.matomo.cloud/matomo.js",
            sourceUrl: pageURL,
            resourceType: "script"
        )
        #expect(matomoCloudDecision.block == false)

        let selfHostedMatomoDecision = coreService.evaluateNetworkRequest(
            requestUrl: "https://analytics.honhai.com/matomo.js",
            sourceUrl: pageURL,
            resourceType: "script"
        )
        #expect(selfHostedMatomoDecision.block == false)

        let adDecision = coreService.evaluateNetworkRequest(
            requestUrl: "https://googleads.g.doubleclick.net/pagead/ads?client=ca-pub-123",
            sourceUrl: pageURL,
            resourceType: "script"
        )
        #expect(adDecision.block == true)

        // Switching the origin explicitly to Aggressive still allows opting into blocking third-party matomo.cloud.
        coreService.setShieldMode(origin: pageURL, mode: .aggressive)
        let aggressiveMatomo = coreService.evaluateNetworkRequest(
            requestUrl: "https://cdn.matomo.cloud/honhai.matomo.cloud/matomo.js",
            sourceUrl: pageURL,
            resourceType: "script"
        )
        #expect(aggressiveMatomo.block == true)
    }
}
