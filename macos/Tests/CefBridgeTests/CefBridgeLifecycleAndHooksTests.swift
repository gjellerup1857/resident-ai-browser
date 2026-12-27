import AppKit
import CefBridge
import Foundation
import Testing

private final class LoadEndRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var events: [(url: String, status: Int32)] = []

    func record(url: String, status: Int32) {
        lock.lock()
        events.append((url: url, status: status))
        lock.unlock()
    }
}

private final class CdpRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var dispatched: [(targetKind: PrismCefTargetKind, id: Int32, method: String, params: String)] = []
    private(set) var responses: [(targetKind: PrismCefTargetKind, method: String, id: Int32, ok: Bool, payload: String?, error: String?)] = []

    func recordDispatch(targetKind: PrismCefTargetKind, id: Int32, method: String, params: String) {
        lock.lock()
        dispatched.append((targetKind, id, method, params))
        lock.unlock()
    }

    func recordResponse(
        targetKind: PrismCefTargetKind,
        method: String,
        id: Int32,
        ok: Bool,
        payload: String?,
        error: String?
    ) {
        lock.lock()
        responses.append((targetKind, method, id, ok, payload, error))
        lock.unlock()
    }
}

private func createTestHost(
    kind: PrismCefTargetKind = .mainTab,
    id: String,
    initialUrl: String = "about:blank"
) -> OpaquePointer? {
    id.withCString { tid in
        initialUrl.withCString { url in
            let config = PrismCefHostConfig(
                target_kind: kind,
                target_id: tid,
                initial_url: url,
                width: 1024,
                height: 768
            )
            return prism_cef_host_create(config)
        }
    }
}

private func copyUrl(_ handle: OpaquePointer) -> String {
    var buf = [CChar](repeating: 0, count: Int(PRISM_CEF_MAX_URL_LEN))
    _ = prism_cef_host_copy_current_url(handle, &buf, buf.count)
    return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
}

private func copyLastCosmetic(_ handle: OpaquePointer) -> String {
    var buf = [CChar](repeating: 0, count: 4096)
    _ = prism_cef_host_copy_last_cosmetic_css(handle, &buf, buf.count)
    return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
}

private func copyLastScriptlet(_ handle: OpaquePointer) -> String {
    var buf = [CChar](repeating: 0, count: 4096)
    _ = prism_cef_host_copy_last_scriptlet_js(handle, &buf, buf.count)
    return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
}

@Suite("CefBridge Lifecycle, Multi-Tab Isolation, Hooks 2-4 & CEF Downloader", .serialized)
struct CefBridgeLifecycleAndHooksTests {
    @MainActor
    @Test("30 independent tabs create isolated NSViews, navigate independently, and tear down with zero leaks")
    func thirtyTabsCreateAndDestroyWithoutLeaks() throws {
        let baseline = prism_cef_host_active_instance_count()
        var handles: [OpaquePointer] = []
        var viewIdentifiers: Set<ObjectIdentifier> = []

        for idx in 0..<30 {
            let url = "https://tab-\(idx).example.com/start"
            let handle = try #require(createTestHost(kind: .mainTab, id: "tab-\(idx)", initialUrl: url))
            handles.append(handle)

            let view = try #require(prism_cef_host_get_view(handle))
            viewIdentifiers.insert(ObjectIdentifier(view))

            #expect(prism_cef_host_navigate(handle, "https://tab-\(idx).example.com/page-2"))
            #expect(prism_cef_host_can_go_back(handle) == true)
            #expect(copyUrl(handle) == "https://tab-\(idx).example.com/page-2")
        }

        #expect(viewIdentifiers.count == 30)
        #expect(prism_cef_host_active_instance_count() == baseline + 30)

        // Verify independent history navigation on tab 7 without affecting tab 8.
        #expect(prism_cef_host_go_back(handles[7]) == true)
        #expect(copyUrl(handles[7]) == "https://tab-7.example.com/start")
        #expect(prism_cef_host_can_go_forward(handles[7]) == true)
        #expect(copyUrl(handles[8]) == "https://tab-8.example.com/page-2")
        #expect(prism_cef_host_go_forward(handles[7]) == true)
        #expect(copyUrl(handles[7]) == "https://tab-7.example.com/page-2")

        // Tear down and destroy all 30 tabs; active instance count must return strictly to baseline.
        for handle in handles {
            var snapshot = PrismCefTabSnapshot()
            #expect(prism_cef_host_teardown_webcontents(handle, &snapshot) == true)
            #expect(snapshot.valid == true)
            #expect(prism_cef_host_is_torn_down(handle) == true)
            #expect(prism_cef_host_get_view(handle) == nil)
            // Idempotent second teardown must return false.
            #expect(prism_cef_host_teardown_webcontents(handle, nil) == false)
            prism_cef_host_destroy(handle)
        }

        #expect(prism_cef_host_active_instance_count() == baseline)
    }

    @Test("Hook 2 OnLoadEnd triggers Cosmetic CSS and YouTube 4x live-guard scriptlet injection")
    func onLoadEndCosmeticAndYouTubeScriptletInjection() throws {
        let handle = try #require(createTestHost(kind: .mainTab, id: "tab-yt"))
        defer { prism_cef_host_destroy(handle) }

        let recorder = LoadEndRecorder()
        let ctx = Unmanaged.passUnretained(recorder).toOpaque()

        let onLoadEnd: PrismLoadEndCallback = { hostHandle, pageUrlPtr, statusCode, rawCtx in
            guard let rawCtx else { return }
            let rec = Unmanaged<LoadEndRecorder>.fromOpaque(rawCtx).takeUnretainedValue()
            let url = String(cString: pageUrlPtr)
            rec.record(url: url, status: statusCode)

            if url.contains("youtube.com") {
                let css = "ytd-ad-slot-renderer, #player-ads { display: none !important; }"
                let scriptlet = "(function(){ window.__prismYouTubeLiveGuard = true; })();"
                _ = prism_cef_host_inject_cosmetic_and_script(hostHandle, css, scriptlet, true)
            }
        }

        prism_cef_host_register_load_end_callback(handle, onLoadEnd, ctx)
        #expect(prism_cef_host_navigate(handle, "https://www.youtube.com/watch?v=dQw4w9WgXcQ") == true)

        #expect(recorder.events.count == 1)
        #expect(recorder.events[0].url == "https://www.youtube.com/watch?v=dQw4w9WgXcQ")
        #expect(recorder.events[0].status == 200)

        let stats = prism_cef_host_get_injection_stats(handle)
        #expect(stats.cosmetic_injection_count == 1)
        #expect(stats.scriptlet_injection_count == 1)
        #expect(stats.youtube_live_guard_active == true)
        #expect(copyLastCosmetic(handle).contains("ytd-ad-slot-renderer"))
        #expect(copyLastScriptlet(handle).contains("__prismYouTubeLiveGuard"))
    }

    @Test("Hook 3 Dual-Target CDP bridge isolates MainTab and SidePanel and reports honestly without live CEF")
    func dualTargetCdpBridgeIsolationAndHonestFallback() throws {
        let mainHost = try #require(createTestHost(kind: .mainTab, id: "main-1", initialUrl: "https://docs.example.com"))
        let sideHost = try #require(createTestHost(kind: .sidePanel, id: "sidepanel", initialUrl: "https://notes.example.com"))
        defer {
            prism_cef_host_destroy(mainHost)
            prism_cef_host_destroy(sideHost)
        }

        let mainRec = CdpRecorder()
        let sideRec = CdpRecorder()
        let mainCtx = Unmanaged.passUnretained(mainRec).toOpaque()
        let sideCtx = Unmanaged.passUnretained(sideRec).toOpaque()

        let responseCb: PrismCdpResponseCallback = { targetKind, methodPtr, response, rawCtx in
            guard let rawCtx else { return }
            let rec = Unmanaged<CdpRecorder>.fromOpaque(rawCtx).takeUnretainedValue()
            let method = String(cString: methodPtr)
            let payload = response.payload_json.map { String(cString: $0) }
            let err = response.error_message.map { String(cString: $0) }
            rec.recordResponse(
                targetKind: targetKind,
                method: method,
                id: response.message_id,
                ok: response.ok,
                payload: payload,
                error: err
            )
        }

        let transportCb: PrismCdpTransportCallback = { host, targetKind, msgId, methodPtr, paramsPtr, rawCtx in
            guard let rawCtx else { return false }
            let rec = Unmanaged<CdpRecorder>.fromOpaque(rawCtx).takeUnretainedValue()
            let method = String(cString: methodPtr)
            let params = paramsPtr.map { String(cString: $0) } ?? "{}"
            rec.recordDispatch(targetKind: targetKind, id: msgId, method: method, params: params)

            let mockReply = "{\"target\":\(targetKind.rawValue),\"nodes\":[]}"
            return prism_cef_host_deliver_cdp_response(host, method, msgId, true, mockReply, nil)
        }

        prism_cef_host_register_cdp_response_callback(mainHost, responseCb, mainCtx)
        prism_cef_host_register_cdp_response_callback(sideHost, responseCb, sideCtx)

        // 1. Without a registered transport or live CEF, dispatch must honestly report bridge-host-only error.
        let unbackedMsgId = prism_cef_host_dispatch_cdp(mainHost, .mainTab, "Accessibility.getFullAXTree", "{}")
        #expect(unbackedMsgId >= 1)
        #expect(mainRec.responses.count == 1)
        #expect(mainRec.responses[0].ok == false)
        let fallbackError = mainRec.responses[0].error ?? ""
        #expect(fallbackError.contains("bridge-host-only"))

        // 2. Registering transport enables full dual-target dispatch and response routing.
        prism_cef_host_register_cdp_transport_callback(mainHost, transportCb, mainCtx)
        prism_cef_host_register_cdp_transport_callback(sideHost, transportCb, sideCtx)

        let mainId = prism_cef_host_dispatch_cdp(mainHost, .mainTab, "Accessibility.getFullAXTree", "{\"depth\":3}")
        let sideId = prism_cef_host_dispatch_cdp(sideHost, .sidePanel, "DOMSnapshot.captureSnapshot", "{\"computedStyles\":[]}")
        #expect(mainId >= 2)
        #expect(sideId >= 1)

        #expect(mainRec.dispatched.count == 1)
        #expect(mainRec.dispatched[0].targetKind == .mainTab)
        #expect(mainRec.responses.last?.ok == true)
        #expect(mainRec.responses.last?.payload == "{\"target\":0,\"nodes\":[]}")

        #expect(sideRec.dispatched.count == 1)
        #expect(sideRec.dispatched[0].targetKind == .sidePanel)
        #expect(sideRec.responses.last?.ok == true)
        #expect(sideRec.responses.last?.payload == "{\"target\":1,\"nodes\":[]}")

        // 3. Cross-target mismatch (sending SidePanel CDP to a MainTab host) must be hard-rejected.
        let rejected = prism_cef_host_dispatch_cdp(mainHost, .sidePanel, "Accessibility.getFullAXTree", "{}")
        #expect(rejected == -1)
        #expect(mainRec.responses.last?.ok == false)
        let mismatchError = mainRec.responses.last?.error ?? ""
        #expect(mismatchError.contains("mismatch"))
    }

    @Test("Hook 4 Tab Hibernation Snapshot recursively scrubs nested sensitive fields and fails closed on excessive depth")
    func tabHibernationSnapshotScrubsSensitiveFieldsAndTearsDown() throws {
        let handle = try #require(createTestHost(kind: .mainTab, id: "tab-hibernate", initialUrl: "https://app.example.com/checkout"))
        defer { prism_cef_host_destroy(handle) }

        prism_cef_host_set_title(handle, "Checkout Draft")
        prism_cef_host_set_scroll_offset(handle, 128.5, 960.25)

        // Nested objects, arrays of objects, generic key holding a Luhn card number, and top-level secrets.
        let rawFormJson = """
        {
          "search_query": "mechanical keyboard",
          "draft_note": "ship to office",
          "user_password": "s3cr3t",
          "api_key": "sk-live-123",
          "payment": {
            "label": "home billing",
            "credit_card": "4111-1111-1111-1111",
            "cvv": "999"
          },
          "items": [
            {"title": "keycaps", "password": "nested-array-secret"},
            {"title": "switches", "generic_input": "4111 1111 1111 1111"}
          ]
        }
        """
        prism_cef_host_set_form_state_json(handle, rawFormJson)

        var snapshot = prism_cef_host_capture_snapshot(handle)
        #expect(snapshot.valid == true)
        let sanitizedJson = String(cString: prism_cef_snapshot_form_json(&snapshot))
        #expect(sanitizedJson.contains("mechanical keyboard"))
        #expect(sanitizedJson.contains("ship to office"))
        #expect(sanitizedJson.contains("home billing"))
        #expect(sanitizedJson.contains("keycaps"))
        #expect(sanitizedJson.contains("switches"))
        #expect(!sanitizedJson.contains("s3cr3t"))
        #expect(!sanitizedJson.contains("sk-live-123"))
        #expect(!sanitizedJson.contains("4111"))
        #expect(!sanitizedJson.contains("999"))
        #expect(!sanitizedJson.contains("nested-array-secret"))

        // Excessive nesting (> 32 levels) must fail closed to "{}".
        let deepPrefix = String(repeating: "{\"a\":", count: 40)
        let deepSuffix = String(repeating: "}", count: 40)
        let deepJson = deepPrefix + "\"deep-val\"" + deepSuffix
        prism_cef_host_set_form_state_json(handle, deepJson)
        var deepSnap = prism_cef_host_capture_snapshot(handle)
        #expect(String(cString: prism_cef_snapshot_form_json(&deepSnap)) == "{}")

        // Restore sanitized state before teardown verification.
        prism_cef_host_set_form_state_json(handle, rawFormJson)

        var teardownSnapshot = PrismCefTabSnapshot()
        #expect(prism_cef_host_teardown_webcontents(handle, &teardownSnapshot) == true)
        #expect(teardownSnapshot.valid == true)
        #expect(String(cString: prism_cef_snapshot_url(&teardownSnapshot)) == "https://app.example.com/checkout")
        #expect(String(cString: prism_cef_snapshot_title(&teardownSnapshot)) == "Checkout Draft")
        #expect(teardownSnapshot.scroll_x == 128.5)
        #expect(teardownSnapshot.scroll_y == 960.25)

        let teardownJson = String(cString: prism_cef_snapshot_form_json(&teardownSnapshot))
        #expect(teardownJson.contains("mechanical keyboard"))
        #expect(!teardownJson.contains("nested-array-secret"))
        #expect(!teardownJson.contains("4111"))

        // Post-teardown operations must fail cleanly.
        #expect(prism_cef_host_is_torn_down(handle) == true)
        #expect(prism_cef_host_navigate(handle, "https://example.com") == false)
        let afterTeardown = prism_cef_host_capture_snapshot(handle)
        #expect(afterTeardown.valid == false)
    }

    @Test("prism_cef_host_get_view refuses off-main-thread NSView allocation")
    func getViewRefusesBackgroundThreadAllocation() throws {
        let result: (wasOffMain: Bool, viewWasNil: Bool) = try DispatchQueue.global(qos: .userInitiated).sync {
            let handle = try #require(createTestHost(kind: .mainTab, id: "bg-thread-tab"))
            defer { prism_cef_host_destroy(handle) }
            let offMain = !Thread.isMainThread
            let viewIsNil = (prism_cef_host_get_view(handle) == nil)
            return (offMain, viewIsNil)
        }
        #expect(result.wasOffMain == true)
        #expect(result.viewWasNil == true)
    }

    @Test("download-cef.sh --dry-run queries official Spotify macOS arm64 CEF metadata cleanly")
    func downloadCefDryRunQueriesSpotifyOfficialIndex() throws {
        let testFileUrl = URL(fileURLWithPath: #filePath)
        // macos/Tests/CefBridgeTests/<file>.swift -> macos/scripts/download-cef.sh
        let macosRoot = testFileUrl
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let scriptPath = macosRoot.appendingPathComponent("scripts/download-cef.sh").path
        #expect(FileManager.default.isExecutableFile(atPath: scriptPath))

        let process = Process()
        process.executableURL = URL(fileURLWithPath: scriptPath)
        process.arguments = ["--dry-run"]
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        process.waitUntilExit()

        let stdout = String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderr = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""

        #expect(process.terminationStatus == 0, "download-cef.sh --dry-run failed: \(stderr)")
        #expect(stdout.contains("CEF_PLATFORM=macosarm64"))
        #expect(stdout.contains("CEF_CHANNEL=stable"))
        #expect(stdout.contains("CEF_VERSION="))
        #expect(stdout.contains("DOWNLOAD_URL=https://cef-builds.spotifycdn.com/"))

        // Verify SHA1 is a valid 40-character hex digest.
        let sha1Line = stdout
            .split(separator: "\n")
            .first(where: { $0.hasPrefix("SHA1=") })
        let sha1Value = try #require(sha1Line).replacingOccurrences(of: "SHA1=", with: "")
        #expect(sha1Value.count == 40)
        #expect(sha1Value.allSatisfy { $0.isHexDigit })
    }
}
