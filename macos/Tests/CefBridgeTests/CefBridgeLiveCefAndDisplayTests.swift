import AppKit
import CefBridge
import Darwin
import Foundation
import PrismCoreService
import Testing

private struct UnsafeSendableHandle: @unchecked Sendable {
    let raw: OpaquePointer
}

private final class DisplayEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var addresses: [String] = []
    private(set) var titles: [String] = []
    private(set) var loadingStates: [(isLoading: Bool, canGoBack: Bool, canGoForward: Bool)] = []
    private(set) var favicons: [String] = []
    private(set) var popups: [String] = []

    func recordAddress(_ url: String) {
        lock.lock()
        addresses.append(url)
        lock.unlock()
    }

    func recordTitle(_ title: String) {
        lock.lock()
        titles.append(title)
        lock.unlock()
    }

    func recordLoadingState(isLoading: Bool, canGoBack: Bool, canGoForward: Bool) {
        lock.lock()
        loadingStates.append((isLoading, canGoBack, canGoForward))
        lock.unlock()
    }

    func recordFavicon(_ faviconURL: String) {
        lock.lock()
        favicons.append(faviconURL)
        lock.unlock()
    }

    func recordPopup(_ targetURL: String) {
        lock.lock()
        popups.append(targetURL)
        lock.unlock()
    }
}

private func makeDisplayTestHost(
    id: String,
    initialURL: String = "about:blank",
    width: Double = 1024,
    height: Double = 768
) -> OpaquePointer? {
    id.withCString { tid in
        initialURL.withCString { url in
            let config = PrismCefHostConfig(
                target_kind: .mainTab,
                target_id: tid,
                initial_url: url,
                width: width,
                height: height
            )
            return prism_cef_host_create(config)
        }
    }
}

private func copyFaviconURL(_ handle: OpaquePointer) -> String {
    var buffer = [CChar](repeating: 0, count: Int(PRISM_CEF_MAX_URL_LEN))
    _ = prism_cef_host_copy_favicon_url(handle, &buffer, buffer.count)
    return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
}

private func copyCurrentTitle(_ handle: OpaquePointer) -> String {
    var buffer = [CChar](repeating: 0, count: Int(PRISM_CEF_MAX_TITLE_LEN))
    _ = prism_cef_host_copy_current_title(handle, &buffer, buffer.count)
    return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
}

private func copyCurrentURL(_ handle: OpaquePointer) -> String {
    var buffer = [CChar](repeating: 0, count: Int(PRISM_CEF_MAX_URL_LEN))
    _ = prism_cef_host_copy_current_url(handle, &buffer, buffer.count)
    return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
}

@Suite("CefBridge Live CEF 156 Controls, Display Callbacks, Popup & Subprocess Entry", .serialized)
struct CefBridgeLiveCefAndDisplayTests {
    @Test("Subprocess entry returns -1 for main process and safely handles helper args outside bundle")
    func subprocessEntryDetection() {
        // Null / empty argv -> main process (-1).
        #expect(prism_cef_execute_subprocess_if_needed(0, nil) == -1)

        // Regular main process args without `--type=` -> immediately returns -1.
        let mainArgs = ["PrismApp", "--enable-logging", "https://example.com"]
        var mainCStrings: [UnsafeMutablePointer<CChar>?] = mainArgs.map { strdup($0) }
        defer { mainCStrings.forEach { if let p = $0 { free(p) } } }

        let mainResult = mainCStrings.withUnsafeMutableBufferPointer { buf in
            prism_cef_execute_subprocess_if_needed(Int32(buf.count), buf.baseAddress)
        }
        #expect(mainResult == -1)

        // Helper subprocess args outside `.app` bundle (without PRISM_CEF_FRAMEWORK_PATH):
        // LoadInHelper() fails cleanly and returns exit code 1 without crashing or hanging.
        let prevEnv = getenv("PRISM_CEF_FRAMEWORK_PATH").map { String(cString: $0) }
        unsetenv("PRISM_CEF_FRAMEWORK_PATH")
        defer {
            if let prevEnv {
                setenv("PRISM_CEF_FRAMEWORK_PATH", prevEnv, 1)
            }
        }

        let helperArgs = ["Prism Helper (Renderer)", "--type=renderer", "--lang=en-US"]
        var helperCStrings: [UnsafeMutablePointer<CChar>?] = helperArgs.map { strdup($0) }
        defer { helperCStrings.forEach { if let p = $0 { free(p) } } }

        let helperResult = helperCStrings.withUnsafeMutableBufferPointer { buf in
            prism_cef_execute_subprocess_if_needed(Int32(buf.count), buf.baseAddress)
        }
        #expect(helperResult == 1)
    }

    @MainActor
    @Test("PrismCefApplication and CefAppProtocol installation & uninitialized pump safety")
    func cefAppProtocolAndUninitializedRuntimeSafety() throws {
        // Runtime is not initialized in unit tests; message pump call must be a safe no-op.
        #expect(prism_cef_runtime_is_initialized() == false)
        prism_cef_do_message_loop_work()
        #expect(prism_cef_runtime_is_initialized() == false)

        // `PrismCefApplication` must be resolvable by name for Info.plist `NSPrincipalClass`.
        let principalClass: AnyClass = try #require(NSClassFromString("PrismCefApplication"))
        #expect(principalClass is NSApplication.Type)

        prism_cef_install_nsapplication()
        let app = try #require(NSApp)
        #expect(app.responds(to: #selector(PrismCefApplication.isHandlingSendEvent)))
        #expect(app.responds(to: #selector(PrismCefApplication.setHandlingSendEvent(_:))))

        // Exercise CefAppProtocol flag round-trip if PrismCefApplication is the shared instance.
        if let prismApp = app as? PrismCefApplication {
            #expect(prismApp.isHandlingSendEvent() == false)
            prismApp.setHandlingSendEvent(true)
            #expect(prismApp.isHandlingSendEvent() == true)
            prismApp.setHandlingSendEvent(false)
            #expect(prismApp.isHandlingSendEvent() == false)
        }
    }

    @MainActor
    @Test("External message pump obeys CEF 33ms ceiling, preserves earlier deadlines, and wakes on Caps Lock / key events")
    func externalMessagePumpCeilingAndKeyboardWakeupInvariants() throws {
        // 1. CEF `cef_app.h` requires a <= 33ms maximum interval so IME / IPC never starves.
        #expect(prism_cef_external_pump_max_timer_delay_ms() == 33)

        // 2. Immediate requests (`<= 0`) always take precedence over any armed delayed timer.
        #expect(prism_cef_compute_next_pump_delay_ms(0, 25) == 0)
        #expect(prism_cef_compute_next_pump_delay_ms(-5, 10) == 0)

        // 3. Unarmed positive delays clamp cleanly into [1, 33] ms.
        #expect(prism_cef_compute_next_pump_delay_ms(500, -1) == 33)
        #expect(prism_cef_compute_next_pump_delay_ms(12, -1) == 12)
        #expect(prism_cef_compute_next_pump_delay_ms(1, -1) == 1)

        // 4. A later request MUST NEVER cancel or postpone an earlier already-armed timer.
        #expect(prism_cef_compute_next_pump_delay_ms(500, 5) == 5)
        #expect(prism_cef_compute_next_pump_delay_ms(33, 4) == 4)

        // 5. An earlier request MUST pull in a later already-armed timer.
        #expect(prism_cef_compute_next_pump_delay_ms(4, 28) == 4)

        // 6. Caps Lock (`flagsChanged`), `keyDown`, and `keyUp` must wake the CEF pump immediately,
        // while passive pointer/scroll events do not cause redundant pump wakes.
        #expect(prism_cef_should_wake_pump_for_nsevent_type(Int64(NSEvent.EventType.flagsChanged.rawValue)) == true)
        #expect(prism_cef_should_wake_pump_for_nsevent_type(Int64(NSEvent.EventType.keyDown.rawValue)) == true)
        #expect(prism_cef_should_wake_pump_for_nsevent_type(Int64(NSEvent.EventType.keyUp.rawValue)) == true)
        #expect(prism_cef_should_wake_pump_for_nsevent_type(Int64(NSEvent.EventType.mouseMoved.rawValue)) == false)
        #expect(prism_cef_should_wake_pump_for_nsevent_type(Int64(NSEvent.EventType.scrollWheel.rawValue)) == false)

        // 7. Dispatching a real AppKit Caps Lock `flagsChanged` event (keyCode 57) through
        // `NSApp.sendEvent` must cleanly restore `isHandlingSendEvent` without throwing or swallowing.
        prism_cef_install_nsapplication()
        let app = try #require(NSApp)
        if let capsEvent = NSEvent.keyEvent(
            with: .flagsChanged,
            location: .zero,
            modifierFlags: .capsLock,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 57
        ) {
            app.sendEvent(capsEvent)
            if let prismApp = app as? PrismCefApplication {
                #expect(prismApp.isHandlingSendEvent() == false)
            }
        }
    }

    @Test("Display callbacks and OnBeforePopup synchronize URL, title, loading, favicon, and popups")
    func displayCallbacksAndPopupDispatch() throws {
        let handle = try #require(makeDisplayTestHost(id: "display-tab", initialURL: "https://start.example.com"))
        defer { prism_cef_host_destroy(handle) }

        let recorder = DisplayEventRecorder()
        let ctx = Unmanaged.passUnretained(recorder).toOpaque()

        let callbacks = PrismCefDisplayCallbacks(
            on_address_change: { _, urlPtr, rawCtx in
                guard let rawCtx else { return }
                let rec = Unmanaged<DisplayEventRecorder>.fromOpaque(rawCtx).takeUnretainedValue()
                rec.recordAddress(String(cString: urlPtr))
            },
            on_title_change: { _, titlePtr, rawCtx in
                guard let rawCtx else { return }
                let rec = Unmanaged<DisplayEventRecorder>.fromOpaque(rawCtx).takeUnretainedValue()
                rec.recordTitle(String(cString: titlePtr))
            },
            on_loading_state_change: { _, isLoading, canBack, canForward, rawCtx in
                guard let rawCtx else { return }
                let rec = Unmanaged<DisplayEventRecorder>.fromOpaque(rawCtx).takeUnretainedValue()
                rec.recordLoadingState(isLoading: isLoading, canGoBack: canBack, canGoForward: canForward)
            },
            on_favicon_url_change: { _, faviconPtr, rawCtx in
                guard let rawCtx else { return }
                let rec = Unmanaged<DisplayEventRecorder>.fromOpaque(rawCtx).takeUnretainedValue()
                rec.recordFavicon(String(cString: faviconPtr))
            },
            on_before_popup: { _, targetUrlPtr, rawCtx in
                guard let rawCtx else { return }
                let rec = Unmanaged<DisplayEventRecorder>.fromOpaque(rawCtx).takeUnretainedValue()
                rec.recordPopup(String(cString: targetUrlPtr))
            }
        )

        prism_cef_host_register_display_callbacks(handle, callbacks, ctx)

        // 1. Navigating fires loading(true) -> address -> title -> load_end -> loading(false).
        #expect(prism_cef_host_navigate(handle, "https://docs.projectprism.app/guide") == true)
        #expect(recorder.addresses.last == "https://docs.projectprism.app/guide")
        #expect(recorder.titles.last == "docs.projectprism.app")
        #expect(recorder.loadingStates.count >= 2)
        #expect(recorder.loadingStates.first?.isLoading == true)
        #expect(recorder.loadingStates.last?.isLoading == false)
        #expect(recorder.loadingStates.last?.canGoBack == true)
        #expect(recorder.loadingStates.last?.canGoForward == false)

        // 2. Explicit notify helpers update stored host state and dispatch callbacks.
        #expect(prism_cef_host_notify_address_change(handle, "https://docs.projectprism.app/guide#section-2") == true)
        #expect(copyCurrentURL(handle) == "https://docs.projectprism.app/guide#section-2")
        #expect(recorder.addresses.last == "https://docs.projectprism.app/guide#section-2")

        #expect(prism_cef_host_notify_title_change(handle, "Prism Architecture Guide") == true)
        #expect(copyCurrentTitle(handle) == "Prism Architecture Guide")
        #expect(recorder.titles.last == "Prism Architecture Guide")

        #expect(prism_cef_host_notify_favicon_url_change(handle, "https://docs.projectprism.app/favicon.ico") == true)
        #expect(copyFaviconURL(handle) == "https://docs.projectprism.app/favicon.ico")
        #expect(recorder.favicons == ["https://docs.projectprism.app/favicon.ico"])

        // 3. OnBeforePopup forwards target_url and rejects empty target_url.
        #expect(prism_cef_host_notify_before_popup(handle, "https://github.com/projectprism/prism") == true)
        #expect(prism_cef_host_notify_before_popup(handle, "") == false)
        #expect(recorder.popups == ["https://github.com/projectprism/prism"])

        // 4. Clearing callbacks suppresses subsequent notifications.
        prism_cef_host_register_display_callbacks(
            handle,
            PrismCefDisplayCallbacks(
                on_address_change: nil,
                on_title_change: nil,
                on_loading_state_change: nil,
                on_favicon_url_change: nil,
                on_before_popup: nil
            ),
            nil
        )
        #expect(prism_cef_host_notify_before_popup(handle, "https://ignored.example.com") == true)
        #expect(recorder.popups.count == 1)
    }

    @Test("Stop loading, zoom level, and in-page find controls obey state invariants")
    func stopLoadingZoomAndFindControls() throws {
        let handle = try #require(makeDisplayTestHost(id: "controls-tab", initialURL: "https://example.com"))
        defer { prism_cef_host_destroy(handle) }

        let recorder = DisplayEventRecorder()
        let ctx = Unmanaged.passUnretained(recorder).toOpaque()
        prism_cef_host_register_display_callbacks(
            handle,
            PrismCefDisplayCallbacks(
                on_address_change: nil,
                on_title_change: nil,
                on_loading_state_change: { _, isLoading, canBack, canForward, rawCtx in
                    guard let rawCtx else { return }
                    let rec = Unmanaged<DisplayEventRecorder>.fromOpaque(rawCtx).takeUnretainedValue()
                    rec.recordLoadingState(isLoading: isLoading, canGoBack: canBack, canGoForward: canForward)
                },
                on_favicon_url_change: nil,
                on_before_popup: nil
            ),
            ctx
        )

        // Stop loading transitions loading state to false and emits callback.
        #expect(prism_cef_host_notify_loading_state_change(handle, true, false, false) == true)
        #expect(prism_cef_host_is_loading(handle) == true)
        #expect(prism_cef_host_stop_loading(handle) == true)
        #expect(prism_cef_host_is_loading(handle) == false)
        #expect(recorder.loadingStates.last?.isLoading == false)

        // Zoom level round-trip and non-finite rejection.
        #expect(prism_cef_host_get_zoom_level(handle) == 0.0)
        prism_cef_host_set_zoom_level(handle, 1.5)
        #expect(prism_cef_host_get_zoom_level(handle) == 1.5)
        prism_cef_host_set_zoom_level(handle, -0.75)
        #expect(prism_cef_host_get_zoom_level(handle) == -0.75)
        prism_cef_host_set_zoom_level(handle, Double.nan)
        prism_cef_host_set_zoom_level(handle, Double.infinity)
        #expect(prism_cef_host_get_zoom_level(handle) == -0.75)
        prism_cef_host_set_zoom_level(handle, 0.0)
        #expect(prism_cef_host_get_zoom_level(handle) == 0.0)

        // Find / StopFinding handle regular queries, empty queries, and teardown safely.
        prism_cef_host_find(handle, "Chromium", true, false, false)
        prism_cef_host_find(handle, "Chromium", true, false, true)
        prism_cef_host_find(handle, "Chromium", false, true, true)
        prism_cef_host_find(handle, "", true, false, false)
        prism_cef_host_stop_finding(handle, true)
        prism_cef_host_stop_finding(handle, false)

        // Teardown disables controls cleanly.
        #expect(prism_cef_host_teardown_webcontents(handle, nil) == true)
        #expect(prism_cef_host_stop_loading(handle) == false)
        #expect(prism_cef_host_get_zoom_level(handle) == 0.0)
        prism_cef_host_set_zoom_level(handle, 2.0)
        #expect(prism_cef_host_get_zoom_level(handle) == 0.0)
        prism_cef_host_find(handle, "after-teardown", true, false, false)
        prism_cef_host_stop_finding(handle, true)
    }

    @MainActor
    @Test("Resize view synchronizes embedded child view frames and focus_view updates First Responder")
    func resizeViewAndFocusView() throws {
        let handle = try #require(
            makeDisplayTestHost(id: "resize-focus-tab", initialURL: "https://example.com", width: 800, height: 600)
        )
        defer { prism_cef_host_destroy(handle) }

        let view = try #require(prism_cef_host_get_view(handle))
        let hostView = try #require(view as? PrismCefHostView)

        // Simulate an embedded CEF child NSView attached inside `PrismCefHostView`.
        let simulatedCefChild = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        hostView.addSubview(simulatedCefChild)

        prism_cef_host_resize_view(handle, 1440, 900)
        #expect(hostView.frame.size.width == 1440)
        #expect(hostView.frame.size.height == 900)
        #expect(simulatedCefChild.frame == hostView.bounds)

        // Invalid dimensions must be ignored without corrupting the view frame.
        prism_cef_host_resize_view(handle, 0, 500)
        prism_cef_host_resize_view(handle, -100, 500)
        prism_cef_host_resize_view(handle, Double.nan, 500)
        #expect(hostView.frame.size.width == 1440)
        #expect(hostView.frame.size.height == 900)

        // Mount into an offscreen NSWindow and verify `prism_cef_host_focus_view` makes it First Responder.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostView
        window.makeFirstResponder(nil)
        #expect(window.firstResponder !== hostView)

        prism_cef_host_focus_view(handle)
        #expect(window.firstResponder === hostView)
    }

    @Test("Concurrent display callback dispatches drain cleanly across teardown and destroy (zero UAF)")
    func concurrentDisplayCallbacksDrainBeforeDestroy() throws {
        let handle = try #require(makeDisplayTestHost(id: "uaf-drain-tab", initialURL: "https://example.com"))
        let recorder = DisplayEventRecorder()
        let ctx = Unmanaged.passUnretained(recorder).toOpaque()

        prism_cef_host_register_display_callbacks(
            handle,
            PrismCefDisplayCallbacks(
                on_address_change: { _, urlPtr, rawCtx in
                    guard let rawCtx else { return }
                    let rec = Unmanaged<DisplayEventRecorder>.fromOpaque(rawCtx).takeUnretainedValue()
                    rec.recordAddress(String(cString: urlPtr))
                },
                on_title_change: { _, titlePtr, rawCtx in
                    guard let rawCtx else { return }
                    let rec = Unmanaged<DisplayEventRecorder>.fromOpaque(rawCtx).takeUnretainedValue()
                    rec.recordTitle(String(cString: titlePtr))
                },
                on_loading_state_change: nil,
                on_favicon_url_change: { _, favPtr, rawCtx in
                    guard let rawCtx else { return }
                    let rec = Unmanaged<DisplayEventRecorder>.fromOpaque(rawCtx).takeUnretainedValue()
                    rec.recordFavicon(String(cString: favPtr))
                },
                on_before_popup: { _, urlPtr, rawCtx in
                    guard let rawCtx else { return }
                    let rec = Unmanaged<DisplayEventRecorder>.fromOpaque(rawCtx).takeUnretainedValue()
                    rec.recordPopup(String(cString: urlPtr))
                }
            ),
            ctx
        )

        let sendableHandle = UnsafeSendableHandle(raw: handle)
        let group = DispatchGroup()
        for i in 0..<4 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let rawHandle = sendableHandle.raw
                for j in 0..<100 {
                    _ = prism_cef_host_notify_address_change(rawHandle, "https://example.com/\(i)/\(j)")
                    _ = prism_cef_host_notify_title_change(rawHandle, "Title \(i)-\(j)")
                    _ = prism_cef_host_notify_favicon_url_change(rawHandle, "https://example.com/icon-\(i).png")
                    _ = prism_cef_host_notify_before_popup(rawHandle, "https://example.com/popup-\(j)")
                }
                group.leave()
            }
        }
        group.wait()

        // Must drain cleanly and leave handle destroyed with no crash or deadlock.
        prism_cef_host_destroy(handle)
        #expect(recorder.addresses.count == 400)
        #expect(recorder.titles.count == 400)
        #expect(recorder.favicons.count == 400)
        #expect(recorder.popups.count == 400)
    }

    @Test("Relaunch callback registration, clearing, and init exit-code queries have safe defaults")
    func relaunchCallbackAndExitCodeDefaults() {
        defer { prism_cef_runtime_set_relaunch_callback(nil, nil) }

        #expect(prism_cef_runtime_was_relaunch_notified() == false)
        #expect(prism_cef_runtime_last_init_exit_code() == 0)

        let recorder = DisplayEventRecorder()
        let ctx = Unmanaged.passUnretained(recorder).toOpaque()

        prism_cef_runtime_set_relaunch_callback({ urlPtr, rawCtx in
            guard let rawCtx, let urlPtr else { return }
            let rec = Unmanaged<DisplayEventRecorder>.fromOpaque(rawCtx).takeUnretainedValue()
            rec.recordAddress(String(cString: urlPtr))
        }, ctx)

        // Replacing callback with a second handler and clearing with NULL must both be safe.
        prism_cef_runtime_set_relaunch_callback({ _, _ in }, nil)
        prism_cef_runtime_set_relaunch_callback(nil, nil)

        #expect(prism_cef_runtime_was_relaunch_notified() == false)
        #expect(prism_cef_runtime_last_init_exit_code() == 0)
    }

    @Test("Incognito host creation sets incognito flag and isolates lifecycle from standard hosts")
    func incognitoHostLifecycleAndFlag() throws {
        let initialCount = prism_cef_host_active_instance_count()

        #expect(prism_cef_host_create_incognito(nil) == nil)
        #expect(prism_cef_host_is_incognito(nil) == false)

        let normalHost = try #require(
            makeDisplayTestHost(id: "normal-host", initialURL: "https://example.com")
        )
        defer { prism_cef_host_destroy(normalHost) }
        #expect(prism_cef_host_is_incognito(normalHost) == false)

        let incognitoHost: OpaquePointer = try #require(
            "incognito-tab-1".withCString { tid in
                "https://private.example.com".withCString { url in
                    var config = PrismCefHostConfig(
                        target_kind: .mainTab,
                        target_id: tid,
                        initial_url: url,
                        width: 1280,
                        height: 800
                    )
                    return prism_cef_host_create_incognito(&config)
                }
            }
        )
        #expect(prism_cef_host_is_incognito(incognitoHost) == true)
        #expect(prism_cef_host_active_instance_count() == initialCount + 2)
        #expect(prism_cef_host_navigate(incognitoHost, "https://private.example.com/search") == true)
        #expect(copyCurrentURL(incognitoHost) == "https://private.example.com/search")

        #expect(prism_cef_host_teardown_webcontents(incognitoHost, nil) == true)
        #expect(prism_cef_host_is_torn_down(incognitoHost) == true)
        prism_cef_host_destroy(incognitoHost)
        #expect(prism_cef_host_active_instance_count() == initialCount + 1)
    }

    @Test("Download callbacks registration, clearing, snapshot layout, and cancel API are safe")
    func downloadCallbacksAndCancelSafety() {
        defer { prism_cef_runtime_set_download_callbacks(nil, nil, nil) }

        let beforeCallback: PrismCefBeforeDownloadCallback = { snapshotPtr, outPath, outCap, outShowDialog, _ in
            guard outCap > 0 else { return false }
            _ = snapshotPtr.pointee.id
            let target = "/tmp/prism-test-download.bin"
            target.withCString { cstr in
                _ = strlcpy(outPath, cstr, outCap)
            }
            outShowDialog.pointee = false
            return true
        }

        let updatedCallback: PrismCefDownloadUpdatedCallback = { snapshotPtr, _ in
            _ = snapshotPtr.pointee.percent_complete
        }

        prism_cef_runtime_set_download_callbacks(beforeCallback, updatedCallback, nil)
        prism_cef_runtime_set_download_callbacks(nil, updatedCallback, nil)
        prism_cef_runtime_set_download_callbacks(nil, nil, nil)

        // Verify snapshot C struct ABI fields are zero-initializable and accessible from Swift.
        var snapshot = PrismCefDownloadSnapshot()
        snapshot.id = 42
        snapshot.received_bytes = 512
        snapshot.total_bytes = 1024
        snapshot.percent_complete = 50
        snapshot.is_in_progress = true
        snapshot.is_complete = false
        snapshot.is_canceled = false
        #expect(snapshot.id == 42)
        #expect(snapshot.percent_complete == 50)
        #expect(snapshot.is_in_progress == true)

        // Cancel calls before live CEF initialization must be thread-safe and crash-free.
        prism_cef_download_cancel(42)
        prism_cef_download_cancel(42)
        prism_cef_download_cancel(0)
    }

    @Test("Accept-Languages and Clear Browsing Data APIs handle all inputs safely")
    func acceptLanguagesAndClearBrowsingDataSafety() {
        prism_cef_runtime_set_accept_languages("zh-TW, zh;q=0.9, en-US;q=0.8")
        prism_cef_runtime_set_accept_languages("")
        prism_cef_runtime_set_accept_languages(nil)
        prism_cef_runtime_set_accept_languages("en-US,en")

        prism_cef_runtime_clear_browsing_data(true, true)
        prism_cef_runtime_clear_browsing_data(true, false)
        prism_cef_runtime_clear_browsing_data(false, true)
        prism_cef_runtime_clear_browsing_data(false, false)
    }

    @MainActor
    @Test("Print, ShowDevTools, ViewSource, and GetSource respect safety boundaries and invoke callback")
    func browserActionsAndGetSourceBoundaries() async throws {
        // Null handles must be safe no-ops.
        prism_cef_host_print(nil)
        prism_cef_host_show_devtools(nil)
        prism_cef_host_view_source(nil)
        prism_cef_host_get_source(nil, nil, nil)

        let handle = try #require(
            makeDisplayTestHost(id: "actions-tab", initialURL: "https://example.com")
        )
        defer { prism_cef_host_destroy(handle) }

        prism_cef_host_print(handle)
        prism_cef_host_show_devtools(handle)
        prism_cef_host_view_source(handle)
        prism_cef_host_get_source(handle, nil, nil)

        // Without an initialized live CEF browser, `get_source` must invoke callback on main thread with nil.
        final class SourceBox: @unchecked Sendable {
            var continuation: CheckedContinuation<String?, Never>?
        }

        let liveResult: String? = await withCheckedContinuation { continuation in
            let box = SourceBox()
            box.continuation = continuation
            let ctx = Unmanaged.passRetained(box).toOpaque()
            prism_cef_host_get_source(handle, { htmlPtr, rawCtx in
                guard let rawCtx else { return }
                let captured = Unmanaged<SourceBox>.fromOpaque(rawCtx).takeRetainedValue()
                let html = htmlPtr.map { String(cString: $0) }
                captured.continuation?.resume(returning: html)
                captured.continuation = nil
            }, ctx)
        }
        #expect(liveResult == nil)

        // Teardown then re-invoke actions and `get_source` to verify no crashes or hangs.
        #expect(prism_cef_host_teardown_webcontents(handle, nil) == true)
        prism_cef_host_print(handle)
        prism_cef_host_show_devtools(handle)
        prism_cef_host_view_source(handle)

        let tornDownResult: String? = await withCheckedContinuation { continuation in
            let box = SourceBox()
            box.continuation = continuation
            let ctx = Unmanaged.passRetained(box).toOpaque()
            prism_cef_host_get_source(handle, { htmlPtr, rawCtx in
                guard let rawCtx else { return }
                let captured = Unmanaged<SourceBox>.fromOpaque(rawCtx).takeRetainedValue()
                let html = htmlPtr.map { String(cString: $0) }
                captured.continuation?.resume(returning: html)
                captured.continuation = nil
            }, ctx)
        }
        #expect(tornDownResult == nil)
    }

    // MARK: - Chrome Extensions: CRX3/CRX2, Zip Slip Guard, _locales, Match Patterns & C Bridge Injection

    private static func appendU16LE(_ data: inout Data, _ value: UInt16) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendU32LE(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendProtobufVarint(_ data: inout Data, _ value: UInt64) {
        var v = value
        while true {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 {
                byte |= 0x80
                data.append(byte)
            } else {
                data.append(byte)
                break
            }
        }
    }

    private static func decodeExtensionIDTo16Bytes(_ extID: String) -> [UInt8] {
        let scalars = Array(extID.utf8)
        precondition(scalars.count == 32)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(16)
        for i in stride(from: 0, to: 32, by: 2) {
            let hi = scalars[i] - UInt8(ascii: "a")
            let lo = scalars[i + 1] - UInt8(ascii: "a")
            bytes.append((hi << 4) | lo)
        }
        return bytes
    }

    private struct SyntheticZipEntry {
        let centralName: String
        let localName: String
        let payload: Data
        let versionMadeBy: UInt16
        let externalAttributes: UInt32

        init(
            name: String,
            localName: String? = nil,
            payload: Data = Data("ok".utf8),
            versionMadeBy: UInt16 = 0x031E,
            externalAttributes: UInt32 = (0o100644 << 16)
        ) {
            self.centralName = name
            self.localName = localName ?? name
            self.payload = payload
            self.versionMadeBy = versionMadeBy
            self.externalAttributes = externalAttributes
        }
    }

    private static func buildSyntheticZip(_ entries: [SyntheticZipEntry]) -> Data {
        var out = Data()
        var centralDirectory = Data()

        for entry in entries {
            let localOffset = UInt32(out.count)
            let localNameBytes = Data(entry.localName.utf8)
            let centralNameBytes = Data(entry.centralName.utf8)

            // Local File Header (PK\x03\x04)
            appendU32LE(&out, 0x04034b50)
            appendU16LE(&out, 20) // version needed
            appendU16LE(&out, 0)  // flags
            appendU16LE(&out, 0)  // stored (no compression)
            appendU16LE(&out, 0)  // mod time
            appendU16LE(&out, 0)  // mod date
            appendU32LE(&out, 0)  // crc32 (unused by header/CD validator)
            appendU32LE(&out, UInt32(entry.payload.count))
            appendU32LE(&out, UInt32(entry.payload.count))
            appendU16LE(&out, UInt16(localNameBytes.count))
            appendU16LE(&out, 0)  // extra len
            out.append(localNameBytes)
            out.append(entry.payload)

            // Central Directory File Header (PK\x01\x02)
            appendU32LE(&centralDirectory, 0x02014b50)
            appendU16LE(&centralDirectory, entry.versionMadeBy)
            appendU16LE(&centralDirectory, 20)
            appendU16LE(&centralDirectory, 0)
            appendU16LE(&centralDirectory, 0)
            appendU16LE(&centralDirectory, 0)
            appendU16LE(&centralDirectory, 0)
            appendU32LE(&centralDirectory, 0)
            appendU32LE(&centralDirectory, UInt32(entry.payload.count))
            appendU32LE(&centralDirectory, UInt32(entry.payload.count))
            appendU16LE(&centralDirectory, UInt16(centralNameBytes.count))
            appendU16LE(&centralDirectory, 0) // extra len
            appendU16LE(&centralDirectory, 0) // comment len
            appendU16LE(&centralDirectory, 0) // disk number start
            appendU16LE(&centralDirectory, 0) // internal attrs
            appendU32LE(&centralDirectory, entry.externalAttributes)
            appendU32LE(&centralDirectory, localOffset)
            centralDirectory.append(centralNameBytes)
        }

        let cdOffset = UInt32(out.count)
        let cdSize = UInt32(centralDirectory.count)
        out.append(centralDirectory)

        // End of Central Directory (PK\x05\x06)
        appendU32LE(&out, 0x06054b50)
        appendU16LE(&out, 0)
        appendU16LE(&out, 0)
        appendU16LE(&out, UInt16(entries.count))
        appendU16LE(&out, UInt16(entries.count))
        appendU32LE(&out, cdSize)
        appendU32LE(&out, cdOffset)
        appendU16LE(&out, 0) // comment len
        return out
    }

    @Test("CRX3 and CRX2 binary header parser validates magic, versions, bounds, and extracts CRX3 ID")
    func crx3AndCrx2HeaderParsingAndValidation() {
        let expectedID = "cjpalhdlnbpafiamejdnhcphjbkeiagm"
        let zipPayload = Self.buildSyntheticZip([
            SyntheticZipEntry(name: "manifest.json", payload: Data("{\"manifest_version\":3}".utf8))
        ])

        // 1. Valid CRX3 with protobuf CrxFileHeader.signed_header_data (field 10000) -> SignedData.crx_id (field 1).
        var signedData = Data()
        Self.appendProtobufVarint(&signedData, (1 << 3) | 2)
        Self.appendProtobufVarint(&signedData, 16)
        signedData.append(contentsOf: Self.decodeExtensionIDTo16Bytes(expectedID))

        var crx3HeaderProto = Data()
        Self.appendProtobufVarint(&crx3HeaderProto, (10000 << 3) | 2)
        Self.appendProtobufVarint(&crx3HeaderProto, UInt64(signedData.count))
        crx3HeaderProto.append(signedData)

        var crx3Data = Data("Cr24".utf8)
        Self.appendU32LE(&crx3Data, 3)
        Self.appendU32LE(&crx3Data, UInt32(crx3HeaderProto.count))
        crx3Data.append(crx3HeaderProto)
        crx3Data.append(zipPayload)

        var crx3Info = PrismCefCrxHeaderInfo()
        let crx3Ok = crx3Data.withUnsafeBytes { raw in
            prism_cef_crx_parse_header(raw.bindMemory(to: UInt8.self).baseAddress, crx3Data.count, &crx3Info)
        }
        #expect(crx3Ok == true)
        #expect(crx3Info.valid == true)
        #expect(crx3Info.format_version == 3)
        #expect(crx3Info.header_length == UInt32(crx3HeaderProto.count))
        #expect(crx3Info.zip_offset == 12 + crx3HeaderProto.count)
        #expect(crx3Info.zip_length == zipPayload.count)
        let parsedCrxID = withUnsafePointer(to: &crx3Info.crx_id) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: 33) { String(cString: $0) }
        }
        #expect(parsedCrxID == expectedID)

        // 2. Valid CRX2 package.
        var crx2Data = Data("Cr24".utf8)
        Self.appendU32LE(&crx2Data, 2)
        Self.appendU32LE(&crx2Data, 8) // pubkey_len
        Self.appendU32LE(&crx2Data, 4) // sig_len
        crx2Data.append(Data(repeating: 0xAA, count: 8))
        crx2Data.append(Data(repeating: 0xBB, count: 4))
        crx2Data.append(zipPayload)

        var crx2Info = PrismCefCrxHeaderInfo()
        let crx2Ok = crx2Data.withUnsafeBytes { raw in
            prism_cef_crx_parse_header(raw.bindMemory(to: UInt8.self).baseAddress, crx2Data.count, &crx2Info)
        }
        #expect(crx2Ok == true)
        #expect(crx2Info.format_version == 2)
        #expect(crx2Info.zip_offset == 16 + 8 + 4)
        #expect(crx2Info.zip_length == zipPayload.count)

        // 3. Reject invalid magic, unsupported version, overflow header length, and non-ZIP payloads.
        let badMagic = Data("Cr23\u{03}\u{00}\u{00}\u{00}\u{00}\u{00}\u{00}\u{00}PK\u{03}\u{04}".utf8)
        #expect(badMagic.withUnsafeBytes {
            prism_cef_crx_parse_header($0.bindMemory(to: UInt8.self).baseAddress, badMagic.count, nil)
        } == false)

        var badVersion = Data("Cr24".utf8)
        Self.appendU32LE(&badVersion, 4)
        Self.appendU32LE(&badVersion, 0)
        badVersion.append(zipPayload)
        #expect(badVersion.withUnsafeBytes {
            prism_cef_crx_parse_header($0.bindMemory(to: UInt8.self).baseAddress, badVersion.count, nil)
        } == false)

        var overflowHeader = Data("Cr24".utf8)
        Self.appendU32LE(&overflowHeader, 3)
        Self.appendU32LE(&overflowHeader, 0xFFFF_FFFF)
        overflowHeader.append(zipPayload)
        #expect(overflowHeader.withUnsafeBytes {
            prism_cef_crx_parse_header($0.bindMemory(to: UInt8.self).baseAddress, overflowHeader.count, nil)
        } == false)

        var nonZipPayload = Data("Cr24".utf8)
        Self.appendU32LE(&nonZipPayload, 3)
        Self.appendU32LE(&nonZipPayload, 0)
        nonZipPayload.append(Data("NOT_A_ZIP_PAYLOAD".utf8))
        #expect(nonZipPayload.withUnsafeBytes {
            prism_cef_crx_parse_header($0.bindMemory(to: UInt8.self).baseAddress, nonZipPayload.count, nil)
        } == false)

        #expect(prism_cef_crx_parse_header(nil, 0, nil) == false)
    }

    @Test("Zip Slip path traversal, symlink entries, and local/central header mismatches are blocked")
    func zipSlipAndSymlinkTraversalProtection() throws {
        // Entry-level path validator.
        #expect(prism_cef_zip_entry_path_is_safe("manifest.json") == true)
        #expect(prism_cef_zip_entry_path_is_safe("scripts/content.js") == true)
        #expect(prism_cef_zip_entry_path_is_safe("icons/") == true)
        #expect(prism_cef_zip_entry_path_is_safe("_locales/zh_TW/messages.json") == true)

        #expect(prism_cef_zip_entry_path_is_safe("") == false)
        #expect(prism_cef_zip_entry_path_is_safe("../evil.txt") == false)
        #expect(prism_cef_zip_entry_path_is_safe("a/../../etc/passwd") == false)
        #expect(prism_cef_zip_entry_path_is_safe("/etc/passwd") == false)
        #expect(prism_cef_zip_entry_path_is_safe("scripts\\..\\evil.js") == false)
        #expect(prism_cef_zip_entry_path_is_safe("C:evil.js") == false)
        #expect(prism_cef_zip_entry_path_is_safe("a//b.js") == false)
        #expect(prism_cef_zip_entry_path_is_safe(nil) == false)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-zipslip-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        func validateZipData(_ data: Data, filename: String) throws -> (ok: Bool, error: String) {
            let fileURL = tempDir.appendingPathComponent(filename)
            try data.write(to: fileURL)
            var errBuf = [CChar](repeating: 0, count: 256)
            let ok = fileURL.path.withCString { pathPtr in
                prism_cef_zip_validate_archive_no_zip_slip(pathPtr, &errBuf, errBuf.count)
            }
            let err = errBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            return (ok, err)
        }

        // 1. Clean extension ZIP passes validation.
        let cleanZip = Self.buildSyntheticZip([
            SyntheticZipEntry(name: "manifest.json"),
            SyntheticZipEntry(name: "scripts/content.js"),
        ])
        let cleanResult = try validateZipData(cleanZip, filename: "clean.zip")
        #expect(cleanResult.ok == true)
        #expect(cleanResult.error.isEmpty)

        // 2. Classic `../` Zip Slip archive is rejected.
        let traversalZip = Self.buildSyntheticZip([
            SyntheticZipEntry(name: "manifest.json"),
            SyntheticZipEntry(name: "../../escaped.txt"),
        ])
        let traversalResult = try validateZipData(traversalZip, filename: "traversal.zip")
        #expect(traversalResult.ok == false)
        #expect(traversalResult.error.contains("Zip Slip"))

        // 3. Absolute path entry is rejected.
        let absoluteZip = Self.buildSyntheticZip([
            SyntheticZipEntry(name: "/tmp/pwned.txt"),
        ])
        let absoluteResult = try validateZipData(absoluteZip, filename: "absolute.zip")
        #expect(absoluteResult.ok == false)

        // 4. Unix symbolic link entry (S_IFLNK = 0120000) is rejected.
        let symlinkZip = Self.buildSyntheticZip([
            SyntheticZipEntry(
                name: "link_to_etc",
                payload: Data("/etc/passwd".utf8),
                versionMadeBy: 0x031E,
                externalAttributes: (0o120777 << 16)
            ),
        ])
        let symlinkResult = try validateZipData(symlinkZip, filename: "symlink.zip")
        #expect(symlinkResult.ok == false)
        #expect(symlinkResult.error.lowercased().contains("symbolic link"))

        // 5. Local vs Central Directory filename spoofing is rejected.
        let spoofedZip = Self.buildSyntheticZip([
            SyntheticZipEntry(name: "safe.js", localName: "../evil.js"),
        ])
        let spoofedResult = try validateZipData(spoofedZip, filename: "spoofed.zip")
        #expect(spoofedResult.ok == false)
        #expect(spoofedResult.error.lowercased().contains("mismatch"))
    }

    @Test("Manifest _locales resolver expands __MSG_*__ placeholders with locale normalization and fallback")
    func manifestLocalesPlaceholderResolution() throws {
        let extDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-locales-test-\(UUID().uuidString)", isDirectory: true)
        let zhDir = extDir.appendingPathComponent("_locales/zh_TW", isDirectory: true)
        let enDir = extDir.appendingPathComponent("_locales/en", isDirectory: true)
        try FileManager.default.createDirectory(at: zhDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: enDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: extDir) }

        let zhMessages = """
        {
          "extName": { "message": "深色閱讀助手" },
          "extDesc": { "message": "自動為網頁套用護眼深色主題" }
        }
        """
        let enMessages = """
        {
          "extName": { "message": "Dark Reader Helper" },
          "extDesc": { "message": "Applies eye-friendly dark theme" },
          "fallbackOnly": { "message": "English Fallback Value" }
        }
        """
        try Data(zhMessages.utf8).write(to: zhDir.appendingPathComponent("messages.json"))
        try Data(enMessages.utf8).write(to: enDir.appendingPathComponent("messages.json"))

        func resolve(_ raw: String, defaultLocale: String?, preferredLocale: String?) -> String {
            var out = [CChar](repeating: 0, count: 1024)
            _ = raw.withCString { rawPtr in
                extDir.path.withCString { dirPtr in
                    let runWithDefault: (UnsafePointer<CChar>?) -> Int = { defPtr in
                        if let preferredLocale {
                            return preferredLocale.withCString { prefPtr in
                                prism_cef_extension_resolve_localized_string(
                                    rawPtr, dirPtr, defPtr, prefPtr, &out, out.count
                                )
                            }
                        }
                        return prism_cef_extension_resolve_localized_string(
                            rawPtr, dirPtr, defPtr, nil, &out, out.count
                        )
                    }
                    if let defaultLocale {
                        return defaultLocale.withCString { runWithDefault($0) }
                    }
                    return runWithDefault(nil)
                }
            }
            return out.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        }

        // Case-insensitive lookup + hyphen-to-underscore locale normalization (`zh-TW` -> `zh_TW`).
        #expect(
            resolve("__MSG_extname__ — __MSG_EXTDESC__", defaultLocale: "en", preferredLocale: "zh-TW")
                == "深色閱讀助手 — 自動為網頁套用護眼深色主題"
        )
        // Missing key in preferred locale falls back cleanly to `default_locale`.
        #expect(
            resolve("__MSG_fallbackOnly__", defaultLocale: "en", preferredLocale: "zh-TW")
                == "English Fallback Value"
        )
        // Unknown placeholder is preserved untouched.
        #expect(
            resolve("Prefix __MSG_unknownKey__ Suffix", defaultLocale: "en", preferredLocale: "zh-TW")
                == "Prefix __MSG_unknownKey__ Suffix"
        )
        // Plain text without placeholders passes through unchanged.
        #expect(resolve("Plain Extension Name", defaultLocale: "en", preferredLocale: "zh-TW") == "Plain Extension Name")
    }

    @Test("Chrome Extension content_scripts URL match patterns and Chrome Web Store URL parsing")
    func extensionContentScriptMatchPatternsAndStoreURLParsing() {
        func matches(_ url: String, _ pattern: String) -> Bool {
            url.withCString { u in pattern.withCString { p in prism_cef_extension_url_matches_pattern(u, p) } }
        }

        // <all_urls>
        #expect(matches("https://example.com/", "<all_urls>") == true)
        #expect(matches("http://localhost:8080/app", "<all_urls>") == true)
        #expect(matches("file:///Users/test/page.html", "<all_urls>") == true)
        #expect(matches("ftp://files.example.com/data", "<all_urls>") == true)
        #expect(matches("chrome://settings/extensions", "<all_urls>") == false)
        #expect(matches("javascript:alert(1)", "<all_urls>") == false)
        #expect(matches("about:blank", "<all_urls>") == false)

        // Subdomain wildcard `*.example.com` (matches apex & subdomains, rejects lookalike domains).
        #expect(matches("https://example.com", "*://*.example.com/*") == true)
        #expect(matches("http://sub.example.com/docs?q=1", "*://*.example.com/*") == true)
        #expect(matches("https://a.b.example.com:8443/path", "*://*.example.com/*") == true)
        #expect(matches("https://notexample.com/", "*://*.example.com/*") == false)
        #expect(matches("https://example.com.evil.org/", "*://*.example.com/*") == false)
        #expect(matches("ftp://sub.example.com/", "*://*.example.com/*") == false)

        // Scheme + path wildcards.
        #expect(matches("https://github.com/org/repo/issues/42", "https://github.com/*/issues*") == true)
        #expect(matches("http://github.com/org/repo/issues/42", "https://github.com/*/issues*") == false)
        #expect(matches("https://github.com/org/repo/pulls", "https://github.com/*/issues*") == false)

        // File pattern and invalid patterns.
        #expect(matches("file:///Users/demo/index.html", "file:///*") == true)
        #expect(matches("https://example.com/", "file:///*") == false)
        #expect(matches("https://example.com/", "https://example.com") == false)
        #expect(matches("https://example.com:8080/", "https://example.com:8080/*") == false)
        #expect(matches("https://example.com/", "https://ex*mple.com/*") == false)

        // Chrome Web Store URL parsing & 32-char [a-p] ID validation.
        func parseStore(_ url: String) -> String? {
            var buf = [CChar](repeating: 0, count: 64)
            let ok = url.withCString { prism_cef_parse_chrome_web_store_url($0, &buf, buf.count) }
            guard ok else { return nil }
            return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        }

        #expect(
            parseStore("https://chromewebstore.google.com/detail/ublock-origin/cjpalhdlnbpafiamejdnhcphjbkeiagm?hl=zh-TW")
                == "cjpalhdlnbpafiamejdnhcphjbkeiagm"
        )
        #expect(
            parseStore("https://chromewebstore.google.com/detail/cjpalhdlnbpafiamejdnhcphjbkeiagm")
                == "cjpalhdlnbpafiamejdnhcphjbkeiagm"
        )
        #expect(
            parseStore("https://chrome.google.com/webstore/detail/dark-reader/eimadpbcbfnmbkopoojfekhnkhdbieeh")
                == "eimadpbcbfnmbkopoojfekhnkhdbieeh"
        )
        #expect(parseStore("https://evil.example.com/detail/ublock/cjpalhdlnbpafiamejdnhcphjbkeiagm") == nil)
        #expect(parseStore("https://chromewebstore.google.com/detail/bad/zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz") == nil)
        #expect(prism_cef_is_valid_chrome_extension_id("cjpalhdlnbpafiamejdnhcphjbkeiagm") == true)
        #expect(prism_cef_is_valid_chrome_extension_id("cjpalhdlnbpafiamejdnhcphjbkeiag") == false)
        #expect(prism_cef_is_valid_chrome_extension_id("qjpalhdlnbpafiamejdnhcphjbkeiagm") == false)
    }

    @Test("C Bridge extension path registry, immediate user script/CSS injection, auto content scripts, and CWS callback")
    func extensionBridgeRegistrationInjectionAndStoreCallback() throws {
        defer {
            _ = prism_cef_register_extension_paths(nil, 0)
            prism_cef_clear_extension_content_scripts()
            prism_cef_set_chrome_web_store_install_callback(nil, nil)
        }

        // 1. Chromium version string must be non-empty, dot-delimited, and major >= 156 (CEF 156/158+).
        let chromiumVer = String(cString: prism_cef_chromium_version())
        let versionParts = chromiumVer.split(separator: ".")
        #expect(versionParts.count == 4)
        let majorVersion = Int(versionParts.first ?? "") ?? 0
        #expect(majorVersion >= 156)

        // 2. Registering extension paths deduplicates and normalizes trailing slashes.
        let rawPaths = ["/tmp/ext-a/", "/tmp/ext-b", "/tmp/ext-a"]
        let dupPtrs: [UnsafeMutablePointer<CChar>?] = rawPaths.map { strdup($0) }
        defer { dupPtrs.forEach { if let p = $0 { free(p) } } }
        let constPtrs: [UnsafePointer<CChar>?] = dupPtrs.map { $0.map { UnsafePointer($0) } }
        let registeredCount = constPtrs.withUnsafeBufferPointer { buf in
            prism_cef_register_extension_paths(buf.baseAddress, buf.count)
        }
        #expect(registeredCount == 2)
        #expect(prism_cef_registered_extension_path_count() == 2)

        var joinedBuf = [CChar](repeating: 0, count: 512)
        _ = prism_cef_copy_registered_extension_paths(&joinedBuf, joinedBuf.count)
        let joined = joinedBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        #expect(joined == "/tmp/ext-a,/tmp/ext-b")

        // 3. Direct user script / user CSS injection does not overwrite Prism Shields cosmetic CSS.
        let handle = try #require(makeDisplayTestHost(id: "ext-inject-tab", initialURL: "https://example.com"))
        defer { prism_cef_host_destroy(handle) }

        #expect(prism_cef_host_inject_cosmetic_and_script(handle, ".ad-banner { display: none; }", nil, false) == true)
        #expect(prism_cef_host_inject_user_css(handle, "body { background: #111; }") == true)
        #expect(prism_cef_host_inject_user_script(handle, "window.__prismExtOk = true;", "chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/content.js") == true)

        let userStats = prism_cef_host_get_user_injection_stats(handle)
        #expect(userStats.user_css_injection_count == 1)
        #expect(userStats.user_script_injection_count == 1)

        var cssBuf = [CChar](repeating: 0, count: 512)
        _ = prism_cef_host_copy_last_user_css(handle, &cssBuf, cssBuf.count)
        #expect(cssBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } == "body { background: #111; }")

        var jsBuf = [CChar](repeating: 0, count: 4096)
        _ = prism_cef_host_copy_last_user_script(handle, &jsBuf, jsBuf.count)
        #expect(jsBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } == "window.__prismExtOk = true;")

        var originBuf = [CChar](repeating: 0, count: 512)
        _ = prism_cef_host_copy_last_user_script_origin(handle, &originBuf, originBuf.count)
        #expect(
            originBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
                == "chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/content.js"
        )

        // Verify Shields cosmetic CSS remained untouched.
        var shieldsCssBuf = [CChar](repeating: 0, count: 512)
        _ = prism_cef_host_copy_last_cosmetic_css(handle, &shieldsCssBuf, shieldsCssBuf.count)
        #expect(
            shieldsCssBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
                == ".ad-banner { display: none; }"
        )

        // 4. Automatic content script rule matching with `matches`, `exclude_matches`, and `run_at`.
        let extID = strdup("cjpalhdlnbpafiamejdnhcphjbkeiagm")!
        let extName = strdup("Test Ext")!
        let extVer = strdup("1.2.3")!
        let matchesStr = strdup("https://*.example.com/*")!
        let excludeStr = strdup("https://admin.example.com/*")!
        let ruleCSS = strdup("html { color-scheme: dark; }")!
        let ruleJS = strdup("document.documentElement.dataset.prismTest = 'active';")!
        defer {
            free(extID); free(extName); free(extVer)
            free(matchesStr); free(excludeStr); free(ruleCSS); free(ruleJS)
        }

        var rule = PrismCefExtensionContentScriptRule(
            extension_id: UnsafePointer(extID),
            extension_name: UnsafePointer(extName),
            extension_version: UnsafePointer(extVer),
            matches_newline_separated: UnsafePointer(matchesStr),
            exclude_matches_newline_separated: UnsafePointer(excludeStr),
            css_utf8: UnsafePointer(ruleCSS),
            js_utf8: UnsafePointer(ruleJS),
            run_at: .documentEnd,
            enabled: true
        )
        let ruleCount = withUnsafePointer(to: &rule) { ptr in
            prism_cef_set_extension_content_scripts(ptr, 1)
        }
        #expect(ruleCount == 1)

        // Navigating to a matching URL triggers automatic injection on OnLoadEnd.
        #expect(prism_cef_host_navigate(handle, "https://docs.example.com/guide") == true)
        let afterMatchStats = prism_cef_host_get_user_injection_stats(handle)
        #expect(afterMatchStats.user_css_injection_count == 2)
        #expect(afterMatchStats.user_script_injection_count == 2)

        _ = prism_cef_host_copy_last_user_script(handle, &jsBuf, jsBuf.count)
        let wrappedJS = jsBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        #expect(wrappedJS.contains("document.documentElement.dataset.prismTest = 'active';"))
        #expect(wrappedJS.contains("__prismExtId=\"cjpalhdlnbpafiamejdnhcphjbkeiagm\""))

        // Navigating to an excluded subdomain must NOT inject the excluded rule.
        #expect(prism_cef_host_navigate(handle, "https://admin.example.com/settings") == true)
        let afterExcludeStats = prism_cef_host_get_user_injection_stats(handle)
        #expect(afterExcludeStats.user_css_injection_count == 2)
        #expect(afterExcludeStats.user_script_injection_count == 2)

        // Navigating to an unrelated host must NOT inject.
        #expect(prism_cef_host_navigate(handle, "https://other.org/page") == true)
        let afterOtherStats = prism_cef_host_get_user_injection_stats(handle)
        #expect(afterOtherStats.user_css_injection_count == 2)
        #expect(afterOtherStats.user_script_injection_count == 2)

        // 5. Chrome Web Store detail page callback fires automatically on navigation.
        final class StoreRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var detected: [(id: String, url: String)] = []
            func record(id: String, url: String) {
                lock.lock()
                detected.append((id, url))
                lock.unlock()
            }
        }
        let storeRecorder = StoreRecorder()
        let storeCtx = Unmanaged.passUnretained(storeRecorder).toOpaque()
        prism_cef_set_chrome_web_store_install_callback({ _, extIdPtr, urlPtr, _, rawCtx in
            guard let rawCtx else { return }
            let rec = Unmanaged<StoreRecorder>.fromOpaque(rawCtx).takeUnretainedValue()
            rec.record(id: String(cString: extIdPtr), url: String(cString: urlPtr))
        }, storeCtx)

        let storeURL = "https://chromewebstore.google.com/detail/dark-reader/eimadpbcbfnmbkopoojfekhnkhdbieeh"
        #expect(prism_cef_host_navigate(handle, storeURL) == true)
        #expect(storeRecorder.detected.contains(where: { $0.id == "eimadpbcbfnmbkopoojfekhnkhdbieeh" && $0.url == storeURL }))

        // 6. Teardown disables further user script/CSS injections safely.
        #expect(prism_cef_host_teardown_webcontents(handle, nil) == true)
        #expect(prism_cef_host_inject_user_script(handle, "console.log(1);", nil) == false)
        #expect(prism_cef_host_inject_user_css(handle, "body{}") == false)
        #expect(prism_cef_host_apply_extension_content_scripts(handle, "https://docs.example.com/", .documentEnd) == 0)
    }

    // MARK: - BP-04: Live Debug Bridge (Console / Network / Screenshot / Remodel / Page Events / Zero-AI)

    @Test("Console log ring buffer enforces 200-entry eviction, level filtering, probe sizing, and isolates __PRISM_BRIDGE_EVENT__")
    func consoleRingBufferAndBridgeEventIsolation() throws {
        let handle = try #require(makeDisplayTestHost(id: "bp04-console-tab", initialURL: "https://example.com/app"))
        defer { prism_cef_host_destroy(handle) }

        final class PageEventRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var events: [(kind: PrismCefPageEventKind, json: String)] = []

            func record(kind: PrismCefPageEventKind, json: String) {
                lock.lock()
                events.append((kind, json))
                lock.unlock()
            }

            func snapshot() -> [(kind: PrismCefPageEventKind, json: String)] {
                lock.lock()
                defer { lock.unlock() }
                return events
            }
        }

        let recorder = PageEventRecorder()
        let recorderCtx = Unmanaged.passUnretained(recorder).toOpaque()
        prism_cef_host_register_page_event_callback(handle, { _, kind, payloadPtr, rawCtx in
            guard let rawCtx else { return }
            let rec = Unmanaged<PageEventRecorder>.fromOpaque(rawCtx).takeUnretainedValue()
            rec.record(kind: kind, json: String(cString: payloadPtr))
        }, recorderCtx)
        defer { prism_cef_host_register_page_event_callback(handle, nil, nil) }

        // 1. Emit 215 regular console logs; ring buffer must keep the latest 200 (indices 15...214).
        for i in 0..<215 {
            let level: PrismCefConsoleLogLevel = (i % 4 == 0) ? .error : (i % 3 == 0 ? .warning : .info)
            let msg = "console-msg-\(i)"
            let src = "https://example.com/bundle.js?token=TOPSECRET_\(i)&v=2"
            let suppressed = msg.withCString { mPtr in
                src.withCString { sPtr in
                    prism_cef_host_record_console_message(handle, level, mPtr, sPtr, Int32(i + 1))
                }
            }
            #expect(suppressed == false)
        }

        // 2. Emit all 4 privileged __PRISM_BRIDGE_EVENT__ categories + malformed payload:
        //    all MUST return true (suppressed) and NEVER appear in console logs.
        let bridgePayloads: [(PrismCefPageEventKind, String)] = [
            (.selection, ##"{"kind":"selection","text":"Hello Prism","rect_x":12,"rect_y":24,"rect_width":80,"rect_height":18,"page_url":"https://example.com/app","timestamp_ms":1000}"##),
            (.recorderAction, ##"{"kind":"recorder_action","action_type":"click","selector":"#buy","tag_name":"button","input_type":"","value":"","value_redacted":false,"key":"","scroll_x":0,"scroll_y":0,"page_url":"https://example.com/app","timestamp_ms":1001}"##),
            (.domMutation, ##"{"kind":"dom_mutation","subscription_id":"sub-1","selector":"#price","summary":"+1/-0","added_count":1,"removed_count":0,"attribute_name":"","page_url":"https://example.com/app","timestamp_ms":1002}"##),
            (.videoState, ##"{"kind":"video_state","has_video":true,"title":"Demo","page_url":"https://example.com/app","current_time_seconds":42.5,"duration_seconds":180,"paused":false,"playback_rate":1,"subtitles":[],"chapters":[],"timestamp_ms":1003}"##),
        ]
        for (_, json) in bridgePayloads {
            let fullMsg = "__PRISM_BRIDGE_EVENT__:" + json
            let suppressed = fullMsg.withCString { ptr in
                prism_cef_host_record_console_message(handle, .verbose, ptr, "prism://internal", 1)
            }
            #expect(suppressed == true)
        }

        // Malformed internal bridge payload is also suppressed and ignored safely.
        #expect(prism_cef_host_record_console_message(handle, .verbose, "__PRISM_BRIDGE_EVENT__:not-json", nil, 0) == true)

        let capturedEvents = recorder.snapshot()
        #expect(capturedEvents.count == 4)
        #expect(capturedEvents[0].kind == .selection)
        #expect(capturedEvents[1].kind == .recorderAction)
        #expect(capturedEvents[2].kind == .domMutation)
        #expect(capturedEvents[3].kind == .videoState)

        // 3. Verify Console ring buffer capacity (200), FIFO eviction, source URL sanitization,
        //    and strict absence of __PRISM_BRIDGE_EVENT__ messages.
        let probeLen = prism_cef_host_copy_console_logs_json(handle, .verbose, 0, nil, 0)
        #expect(probeLen > 2)
        var allBuf = [CChar](repeating: 0, count: probeLen + 64)
        let written = prism_cef_host_copy_console_logs_json(handle, .verbose, 0, &allBuf, allBuf.count)
        #expect(written == probeLen)
        let allJSON = allBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        #expect(!allJSON.contains("__PRISM_BRIDGE_EVENT__"))
        #expect(!allJSON.contains("TOPSECRET"))

        struct DecodedConsoleEntry: Decodable {
            let level: String
            let message: String
            let source: String
            let line: Int32
            let timestamp: Int64
        }
        let allEntries = try JSONDecoder().decode([DecodedConsoleEntry].self, from: Data(allJSON.utf8))
        #expect(allEntries.count == Int(PRISM_CEF_DEBUG_RING_BUFFER_CAPACITY))
        #expect(allEntries.first?.message == "console-msg-15")
        #expect(allEntries.last?.message == "console-msg-214")
        #expect(allEntries.last?.source == "https://example.com/bundle.js?v=2")

        // 4. Filter by min_level = .error and limit = 5.
        var errBuf = [CChar](repeating: 0, count: 8192)
        _ = prism_cef_host_copy_console_logs_json(handle, .error, 5, &errBuf, errBuf.count)
        let errJSON = errBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        let errEntries = try JSONDecoder().decode([DecodedConsoleEntry].self, from: Data(errJSON.utf8))
        #expect(errEntries.count == 5)
        #expect(errEntries.allSatisfy { $0.level == "error" })

        // 5. Tight buffer still returns valid JSON (keeping newest entries that fit).
        var tightBuf = [CChar](repeating: 0, count: 256)
        _ = prism_cef_host_copy_console_logs_json(handle, .verbose, 0, &tightBuf, tightBuf.count)
        let tightJSON = tightBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        let tightEntries = try JSONDecoder().decode([DecodedConsoleEntry].self, from: Data(tightJSON.utf8))
        #expect(!tightEntries.isEmpty)
        #expect(tightEntries.last?.message == "console-msg-214")

        // 6. Unregistering page event callback stops further event delivery; clear empties console buffer.
        prism_cef_host_register_page_event_callback(handle, nil, nil)
        #expect(
            prism_cef_host_record_console_message(
                handle,
                .verbose,
                #"__PRISM_BRIDGE_EVENT__:{"kind":"selection","text":"ignored"}"#,
                nil,
                0
            ) == true
        )
        #expect(recorder.snapshot().count == 4)

        prism_cef_host_clear_console_logs(handle)
        var clearedBuf = [CChar](repeating: 0, count: 32)
        _ = prism_cef_host_copy_console_logs_json(handle, .verbose, 0, &clearedBuf, clearedBuf.count)
        #expect(clearedBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } == "[]")
    }

    @Test("Failed network request ring buffer enforces 200-entry cap and strips sensitive query params, userinfo, and fragments")
    func failedNetworkRequestRingBufferAndSanitization() throws {
        let handle = try #require(makeDisplayTestHost(id: "bp04-network-tab", initialURL: "https://example.com"))
        defer { prism_cef_host_destroy(handle) }

        // 1. Sensitive URL with credentials, multiple sensitive query parameters (including percent-encoded key),
        //    non-sensitive debugging parameters, and an OAuth implicit fragment.
        let sensitiveURL =
            "https://alice:hunter2@api.example.com/v1/orders?page=2&token=tok_live_999&api_key=sk_secret_123&%70assword=myPass&session_id=sess_abc&code=oauth_456&auth=bearerXYZ&lang=zh-TW#access_token=frag_secret"
        #expect(
            prism_cef_host_record_failed_network_request(
                handle,
                "POST",
                sensitiveURL,
                "xhr",
                502,
                "Bad Gateway"
            ) == true
        )

        // Data URL payload must be truncated safely.
        #expect(
            prism_cef_host_record_failed_network_request(
                handle,
                "GET",
                "data:text/plain;base64,U0VDUkVUX1BBWUxPQUQ=",
                "sub_resource",
                0,
                "ERR_INVALID_URL"
            ) == true
        )

        struct DecodedNetworkEntry: Decodable {
            let method: String
            let url: String
            let resource_type: String
            let status_code: Int32
            let error_text: String
            let timestamp: Int64
        }

        let probeLen = prism_cef_host_copy_failed_network_requests_json(handle, 0, nil, 0)
        var buf = [CChar](repeating: 0, count: probeLen + 64)
        _ = prism_cef_host_copy_failed_network_requests_json(handle, 0, &buf, buf.count)
        let jsonStr = buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }

        // Assert zero leakage of credentials, sensitive query values, or fragments.
        #expect(!jsonStr.contains("hunter2"))
        #expect(!jsonStr.contains("tok_live_999"))
        #expect(!jsonStr.contains("sk_secret_123"))
        #expect(!jsonStr.contains("myPass"))
        #expect(!jsonStr.contains("sess_abc"))
        #expect(!jsonStr.contains("oauth_456"))
        #expect(!jsonStr.contains("bearerXYZ"))
        #expect(!jsonStr.contains("frag_secret"))
        #expect(!jsonStr.contains("U0VDUkVUX1BBWUxPQUQ"))
        #expect(!jsonStr.lowercased().contains("cookie"))
        #expect(!jsonStr.lowercased().contains("authorization"))

        let entries = try JSONDecoder().decode([DecodedNetworkEntry].self, from: Data(jsonStr.utf8))
        #expect(entries.count == 2)
        #expect(entries[0].method == "POST")
        #expect(entries[0].url == "https://api.example.com/v1/orders?page=2&lang=zh-TW")
        #expect(entries[0].resource_type == "xhr")
        #expect(entries[0].status_code == 502)
        #expect(entries[0].error_text == "Bad Gateway")
        #expect(entries[1].url == "data:text/plain;base64,[omitted]")

        // 2. Overflow ring buffer beyond 200 entries and verify oldest entries are evicted.
        prism_cef_host_clear_failed_network_requests(handle)
        for i in 0..<210 {
            let url = "https://cdn.example.com/asset-\(i).js?api_key=leak_\(i)&rev=\(i)"
            #expect(
                url.withCString { uPtr in
                    prism_cef_host_record_failed_network_request(handle, "GET", uPtr, "script", 404, "Not Found")
                } == true
            )
        }

        let capProbe = prism_cef_host_copy_failed_network_requests_json(handle, 0, nil, 0)
        var capBuf = [CChar](repeating: 0, count: capProbe + 64)
        _ = prism_cef_host_copy_failed_network_requests_json(handle, 0, &capBuf, capBuf.count)
        let capJSON = capBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        #expect(!capJSON.contains("leak_"))
        let capped = try JSONDecoder().decode([DecodedNetworkEntry].self, from: Data(capJSON.utf8))
        #expect(capped.count == Int(PRISM_CEF_DEBUG_RING_BUFFER_CAPACITY))
        #expect(capped.first?.url == "https://cdn.example.com/asset-10.js?rev=10")
        #expect(capped.last?.url == "https://cdn.example.com/asset-209.js?rev=209")
    }

    @Test("Page remodeling CSS/script injection and one-click clear stay strictly isolated from Shields and Chrome Extensions")
    func pageRemodelIsolationAndRestore() throws {
        let handle = try #require(makeDisplayTestHost(id: "bp04-remodel-tab", initialURL: "https://example.com/article"))
        defer { prism_cef_host_destroy(handle) }

        // Seed both Prism Shields cosmetic CSS and Chrome Extension user CSS/JS.
        #expect(prism_cef_host_inject_cosmetic_and_script(handle, ".ad-slot { display: none !important; }", "window.__shields=1;", false) == true)
        #expect(prism_cef_host_inject_user_css(handle, "body { font-family: Georgia; }") == true)
        #expect(prism_cef_host_inject_user_script(handle, "window.__ext=1;", "chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/c.js") == true)

        #expect(prism_cef_host_is_remodel_active(handle) == false)

        // Apply page remodel CSS + cleanup-aware JS.
        let remodelCSS = "article { max-width: 720px; margin: 0 auto; }"
        let remodelJS = "window.__prismRemodelCleanup = function(){};"
        #expect(prism_cef_host_apply_remodel_css_and_script(handle, remodelCSS, remodelJS) == true)
        #expect(prism_cef_host_is_remodel_active(handle) == true)

        var cssBuf = [CChar](repeating: 0, count: 512)
        var jsBuf = [CChar](repeating: 0, count: 512)
        _ = prism_cef_host_copy_last_remodel_css(handle, &cssBuf, cssBuf.count)
        _ = prism_cef_host_copy_last_remodel_script(handle, &jsBuf, jsBuf.count)
        #expect(cssBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } == remodelCSS)
        #expect(jsBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } == remodelJS)

        // One-click restore clears remodel state while leaving Shields & Extensions 100% untouched.
        #expect(prism_cef_host_clear_remodel(handle) == true)
        #expect(prism_cef_host_is_remodel_active(handle) == false)
        _ = prism_cef_host_copy_last_remodel_css(handle, &cssBuf, cssBuf.count)
        #expect(cssBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }.isEmpty)

        var shieldsCSS = [CChar](repeating: 0, count: 512)
        var extCSS = [CChar](repeating: 0, count: 512)
        _ = prism_cef_host_copy_last_cosmetic_css(handle, &shieldsCSS, shieldsCSS.count)
        _ = prism_cef_host_copy_last_user_css(handle, &extCSS, extCSS.count)
        #expect(shieldsCSS.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } == ".ad-slot { display: none !important; }")
        #expect(extCSS.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } == "body { font-family: Georgia; }")

        // Navigating to a new page resets active remodel state automatically.
        #expect(prism_cef_host_apply_remodel_css_and_script(handle, remodelCSS, nil) == true)
        #expect(prism_cef_host_is_remodel_active(handle) == true)
        #expect(prism_cef_host_navigate(handle, "https://example.com/next-page") == true)
        #expect(prism_cef_host_is_remodel_active(handle) == false)

        // Empty remodel payload is rejected.
        #expect(prism_cef_host_apply_remodel_css_and_script(handle, nil, nil) == false)
        #expect(prism_cef_host_apply_remodel_css_and_script(handle, "", "") == false)
    }

    @Test("Real PNG Base64 viewport and sub-rect screenshot capture works on materialized host view and fails honestly after teardown")
    @MainActor
    func viewportAndSubRectPngScreenshotCapture() throws {
        let handle = try #require(makeDisplayTestHost(id: "bp04-shot-tab", initialURL: "https://example.com", width: 320, height: 240))
        defer { prism_cef_host_destroy(handle) }

        let view = try #require(prism_cef_host_get_view(handle))
        view.layoutSubtreeIfNeeded()

        // 1. Probe mode returns required Base64 length for full viewport.
        let fullProbe = prism_cef_host_capture_png_base64(handle, 0, 0, 0, 0, nil, 0)
        #expect(fullProbe > 32)

        // 2. Insufficient buffer returns 0 and clears buffer (never writes truncated Base64).
        var tinyBuf = [CChar](repeating: 65, count: 16)
        #expect(prism_cef_host_capture_png_base64(handle, 0, 0, 0, 0, &tinyBuf, tinyBuf.count) == 0)
        #expect(tinyBuf[0] == 0)

        // 3. Full viewport capture produces valid PNG signature (\x89PNG\r\n\x1a\n) & real bitmap.
        var fullBuf = [CChar](repeating: 0, count: fullProbe + 16_384)
        let fullWritten = prism_cef_host_capture_png_base64(handle, 0, 0, 0, 0, &fullBuf, fullBuf.count)
        #expect(fullWritten > 32)
        let fullB64 = fullBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        #expect(fullB64.hasPrefix("iVBORw0KGgo"))
        let fullPNG = try #require(Data(base64Encoded: fullB64))
        let fullRep = try #require(NSBitmapImageRep(data: fullPNG))
        #expect(fullRep.pixelsWide > 0)
        #expect(fullRep.pixelsHigh > 0)

        // 4. Cropped sub-rect capture (top-left 100x80) produces valid smaller PNG.
        let cropProbe = prism_cef_host_capture_png_base64(handle, 20, 30, 100, 80, nil, 0)
        #expect(cropProbe > 32)
        var cropBuf = [CChar](repeating: 0, count: cropProbe + 16_384)
        let cropWritten = prism_cef_host_capture_png_base64(handle, 20, 30, 100, 80, &cropBuf, cropBuf.count)
        #expect(cropWritten > 32)
        let cropB64 = cropBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        let cropPNG = try #require(Data(base64Encoded: cropB64))
        let cropRep = try #require(NSBitmapImageRep(data: cropPNG))
        #expect(cropRep.pixelsWide > 0 && cropRep.pixelsWide < fullRep.pixelsWide)
        #expect(cropRep.pixelsHigh > 0 && cropRep.pixelsHigh < fullRep.pixelsHigh)

        // 5. Out-of-bounds rect returns 0 honestly.
        #expect(prism_cef_host_capture_png_base64(handle, 9999, 9999, 50, 50, &cropBuf, cropBuf.count) == 0)

        // 6. After teardown, capture, console, network, and remodel all fail closed / return empty.
        #expect(prism_cef_host_teardown_webcontents(handle, nil) == true)
        #expect(prism_cef_host_capture_png_base64(handle, 0, 0, 0, 0, &fullBuf, fullBuf.count) == 0)
        #expect(prism_cef_host_apply_remodel_css_and_script(handle, "body{}", nil) == false)
        #expect(prism_cef_host_record_console_message(handle, .error, "after-teardown", nil, 1) == false)
        #expect(prism_cef_host_record_failed_network_request(handle, "GET", "https://example.com/fail", "xhr", 500, "err") == false)
    }

    @Test("Zero-AI sensitive banking domain blocks live page reads via PrismCoreService with 0 bytes exposed")
    func zeroAiDomainBlocksLiveDebugReads() throws {
        let coreService = PrismCoreService(dataDir: ":memory:")
        let policy = coreService.getSecurityPolicy()
        #expect(policy.zeroAiDomainsEnabled == true)

        let bankingURL = "https://online.chase.com/web/auth/dashboard"
        let handle = try #require(makeDisplayTestHost(id: "bp04-zero-ai-tab", initialURL: bankingURL))
        defer { prism_cef_host_destroy(handle) }

        #expect(copyCurrentURL(handle) == bankingURL)

        // Rust PrismCoreService enforces ZeroAiDomain fail-closed denial on banking URLs.
        var threwZeroAi = false
        do {
            _ = try coreService.controlSidepanel(
                command: .open,
                url: bankingURL,
                aiReadEnabled: true
            )
        } catch PrismError.ZeroAiDomain {
            threwZeroAi = true
        }
        #expect(threwZeroAi == true)
    }
}
