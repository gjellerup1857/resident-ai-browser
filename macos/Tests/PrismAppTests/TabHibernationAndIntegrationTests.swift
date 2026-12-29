import AppKit
import CefBridge
import Darwin
import Foundation
import os
import PrismAppCore
import PrismCoreService
import PrismSecurity
import Testing

@Suite("Tab Hibernation (Memory Pressure + 15-min Idle + 0600 Store) & Sprint 3 Full Shell Integration Tests", .serialized)
@MainActor
struct TabHibernationAndIntegrationTests {
    // MARK: - 1. Memory Pressure Monitor & 0600 Form Sanitization Unit Guarantees

    @Test("SystemMemoryPressureMonitor starts, restarts cleanly, and stops without leaking DispatchSource")
    func systemMemoryPressureMonitorLifecycle() {
        let monitor = SystemMemoryPressureMonitor()
        #expect(monitor.isMonitoring == false)

        monitor.start { _ in }
        #expect(monitor.isMonitoring == true)

        // Calling start again must safely cancel the previous source before installing the new one.
        monitor.start { _ in }
        #expect(monitor.isMonitoring == true)

        monitor.stop()
        #expect(monitor.isMonitoring == false)

        // Idempotent second stop must not crash.
        monitor.stop()
        #expect(monitor.isMonitoring == false)
    }

    @Test("HibernationFormSanitizer recursively strips passwords, cc-number/cc-csc/cc-exp, CVV, tokens, Luhn cards, and API keys")
    func formSanitizerDefenseInDepth() throws {
        let rawPayload = """
        {
            "draft_comment": "Hello Project Prism sprint 3!",
            "search_query": "swift 6 appkit",
            "password": "SuperSecretPassword123!",
            "cc-number": "4532-0151-1283-0366",
            "cc-csc": "842",
            "cc-exp": "12/29",
            "cvv": "999",
            "csrf_token": "tok_live_abc123",
            "client_secret": "sec_xyz_987",
            "generic_field_with_luhn": "4532 0151 1283 0366",
            "note_with_embedded_card": "Backup card 5500-0000-0000-0004 for travel",
            "memo_with_openai_key": "sk-proj-abcdefghijklmnop123456",
            "memo_with_gemini_key": "AIzaSyD1234567890abcdefghijklmno",
            "memo_with_groq_key": "gsk_1234567890abcdefghijklmn",
            "memo_with_jwt": "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U",
            "nested": {
                "safe_city": "Taipei",
                "user_password": "nested-secret-password",
                "cc-exp": "08/28",
                "items": [
                    "keep-this-tag",
                    "sk-or-v1-secret-openrouter-key-999999",
                    "4532015112830366"
                ]
            }
        }
        """

        let cleaned = HibernationFormSanitizer.sanitize(rawPayload)
        let data = try #require(cleaned.data(using: .utf8))
        let parsed = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        // Safe fields survive intact.
        #expect(parsed["draft_comment"] as? String == "Hello Project Prism sprint 3!")
        #expect(parsed["search_query"] as? String == "swift 6 appkit")
        let nested = try #require(parsed["nested"] as? [String: Any])
        #expect(nested["safe_city"] as? String == "Taipei")
        #expect(nested["items"] as? [String] == ["keep-this-tag"])

        // Zero sensitive keys or values remain anywhere in the sanitized JSON.
        let forbiddenTokens = [
            "SuperSecretPassword123!",
            "4532-0151-1283-0366",
            "4532 0151 1283 0366",
            "4532015112830366",
            "5500-0000-0000-0004",
            "842",
            "12/29",
            "08/28",
            "999",
            "tok_live_abc123",
            "sec_xyz_987",
            "sk-proj-abcdefghijklmnop123456",
            "AIzaSyD1234567890abcdefghijklmno",
            "gsk_1234567890abcdefghijklmn",
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9",
            "sk-or-v1-secret-openrouter-key-999999",
            "nested-secret-password",
            "cc-number",
            "cc-csc",
            "cc-exp",
        ]
        for secret in forbiddenTokens {
            #expect(!cleaned.contains(secret), "Sanitized JSON leaked forbidden token: \(secret)")
        }

        // Fail closed on malformed JSON, non-object root, or nesting deeper than 32 levels.
        #expect(HibernationFormSanitizer.sanitize("not valid json") == "{}")
        #expect(HibernationFormSanitizer.sanitize("[\"array\"]") == "{}")

        var deeplyNested = #"{"leaf":"value"}"#
        for _ in 0..<35 {
            deeplyNested = #"{"n":\#(deeplyNested)}"#
        }
        #expect(HibernationFormSanitizer.sanitize(deeplyNested) == "{}")

        // Verify nested JSON-encoded string values are recursively scrubbed too.
        let embeddedJson = #"{"envelope":"{\"safe\":\"ok\",\"password\":\"secret999\",\"cc-csc\":\"321\"}"}"#
        let cleanedEmbedded = HibernationFormSanitizer.sanitize(embeddedJson)
        #expect(cleanedEmbedded.contains("ok"))
        #expect(!cleanedEmbedded.contains("secret999"))
        #expect(!cleanedEmbedded.contains("cc-csc"))
    }

    @Test("TabHibernationStore enforces 0600 file permissions, survives reload, and never persists credentials")
    func storeEnforces0600AndReloadsCleanly() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-hib-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent(TabHibernationStore.defaultFileName)
        let store = TabHibernationStore(storageURL: storeURL)

        let tabId = UUID()
        let record = HibernatedTabRecord(
            tabId: tabId,
            url: "https://docs.example.com/guide",
            title: "Guide",
            scrollX: 12.5,
            scrollY: 840.25,
            nonSensitiveFormJson: #"{"draft":"Keep me","password":"never-write","cc-csc":"123","cc-exp":"05/29","apiKey":"sk-proj-secret1234567890"}"#,
            thumbnailPngData: Data([0x89, 0x50, 0x4E, 0x47]),
            hibernatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        try store.save(record)

        // Verify strict POSIX 0600 permissions on disk.
        let attrs = try FileManager.default.attributesOfItem(atPath: storeURL.path)
        let perms = try #require(attrs[.posixPermissions] as? NSNumber).intValue
        #expect((perms & 0o777) == 0o600)

        // Verify zero sensitive strings on disk.
        let diskRaw = try String(contentsOf: storeURL, encoding: .utf8)
        #expect(diskRaw.contains("Keep me"))
        #expect(!diskRaw.contains("never-write"))
        #expect(!diskRaw.contains("cc-csc"))
        #expect(!diskRaw.contains("cc-exp"))
        #expect(!diskRaw.contains("sk-proj-secret1234567890"))

        // Verify fresh store instance reloads record accurately (restart persistence).
        let reloadedStore = TabHibernationStore(storageURL: storeURL)
        let restored = try #require(reloadedStore.record(for: tabId))
        #expect(restored.url == "https://docs.example.com/guide")
        #expect(restored.scrollX == 12.5)
        #expect(restored.scrollY == 840.25)
        #expect(restored.nonSensitiveFormJson == #"{"draft":"Keep me"}"#)
        #expect(restored.thumbnailPngData == Data([0x89, 0x50, 0x4E, 0x47]))

        try reloadedStore.remove(tabId: tabId)
        #expect(reloadedStore.record(for: tabId) == nil)
    }

    // MARK: - 2. End-to-End 30-Tab BrowserWindowController Hibernation & < 300ms Wake

    @Test("BrowserWindowController 30 tabs drop CefHosts from 30 to 1 on .critical pressure/15-min idle and wake < 300ms with exact state")
    func thirtyTabsEndToEndHibernationAndFastWakeInBrowserWindow() throws {
        _ = NSApplication.shared
        let baselineHosts = prism_cef_host_active_instance_count()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-e2e-hib-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent(TabHibernationStore.defaultFileName)
        let store = TabHibernationStore(storageURL: storeURL)
        let stubPressure = StubMemoryPressureMonitor()
        let baseTime = Date(timeIntervalSince1970: 1_760_000_000)
        let virtualClock = OSAllocatedUnfairLock<Date>(initialState: baseTime)

        let coordinator = TabHibernationCoordinator(
            store: store,
            memoryPressureMonitor: stubPressure,
            configuration: HibernationConfiguration(
                isEnabled: true,
                idleTimeoutSeconds: HibernationConfiguration.defaultIdleTimeoutSeconds, // 900s = 15 min
                checkIntervalSeconds: 60.0,
                warningEvictionCount: 1,
                captureThumbnails: true
            ),
            nowProvider: { virtualClock.withLock { $0 } }
        )

        let center = NotificationCenter()
        let coreService = PrismCoreService(dataDir: tempDir.path)
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://tab0.example.com/doc",
            notificationCenter: center,
            hibernationCoordinator: coordinator
        )
        defer { windowController.performCleanupOnClose() }

        // Open 29 additional tabs (30 total), populating scroll positions and mixed safe/sensitive forms.
        for idx in 1..<30 {
            windowController.tabManager.createTab(
                url: "https://tab\(idx).example.com/doc?id=\(idx)",
                select: idx == 29
            )
        }

        let tabs = windowController.tabManager.tabs
        #expect(tabs.count == 30)
        #expect(prism_cef_host_active_instance_count() == baselineHosts + 30)

        for (idx, tab) in tabs.enumerated() {
            tab.lastActiveAt = baseTime.addingTimeInterval(Double(idx) * 15.0)
            tab.updateTitle("Prism Doc \(idx)")
            tab.setScrollOffset(x: Double(idx * 4), y: Double(idx * 150 + 25))
            tab.setFormStateJSON("""
            {
                "draft_body": "Safe draft for tab \(idx)",
                "password": "tab-secret-password-\(idx)",
                "cc-number": "4532-0151-1283-0366",
                "cc-csc": "842",
                "cc-exp": "10/29",
                "cvv": "911",
                "api_key": "sk-proj-secretkey\(idx)abcdefghijkl"
            }
            """)
        }

        let activeTab = try #require(windowController.tabManager.activeTab)
        #expect(activeTab.id == tabs[29].id)

        // 1. `.warning` memory pressure hibernates the oldest non-active tab (tab 0) only.
        stubPressure.emit(.warning)
        #expect(tabs[0].isHibernated == true)
        #expect(tabs[0].cefHost == nil)
        #expect(tabs[1].isHibernated == false)
        #expect(activeTab.isHibernated == false)
        #expect(prism_cef_host_active_instance_count() == baselineHosts + 29)
        if let thumbData = tabs[0].hibernatedRecord?.thumbnailPngData {
            let pngMagic = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
            #expect(thumbData.prefix(8) == pngMagic)
        }

        // 2. `.critical` memory pressure hibernates ALL 28 remaining non-active tabs: 30 -> 1 live CefHost!
        stubPressure.emit(.critical)
        #expect(windowController.tabManager.hibernatedTabCount == 29)
        #expect(activeTab.isHibernated == false)
        #expect(activeTab.cefHost != nil)
        #expect(prism_cef_host_active_instance_count() == baselineHosts + 1)

        // Verify disk snapshot file permissions (0600) and zero leaked credentials on disk.
        let attrs = try FileManager.default.attributesOfItem(atPath: storeURL.path)
        let perms = try #require(attrs[.posixPermissions] as? NSNumber).intValue
        #expect((perms & 0o777) == 0o600)

        let diskRaw = try String(contentsOf: storeURL, encoding: .utf8)
        #expect(diskRaw.contains("Safe draft for tab 12"))
        #expect(!diskRaw.contains("tab-secret-password-"))
        #expect(!diskRaw.contains("4532-0151-1283-0366"))
        #expect(!diskRaw.contains("cc-number"))
        #expect(!diskRaw.contains("cc-csc"))
        #expect(!diskRaw.contains("cc-exp"))
        #expect(!diskRaw.contains("10/29"))
        #expect(!diskRaw.contains("sk-proj-secretkey"))

        // Also inspect every persisted record's form JSON & metadata individually (avoiding random UUID
        // hex collisions with 3-digit CVV/CSC strings like "842" / "911").
        let reloadedDiskStore = TabHibernationStore(storageURL: storeURL)
        let persistedRecords = reloadedDiskStore.allRecords()
        #expect(persistedRecords.count == 29)
        for persisted in persistedRecords {
            for forbidden in ["tab-secret-password-", "4532-0151-1283-0366", "cc-number", "cc-csc", "cc-exp", "842", "911", "10/29", "sk-proj-secretkey"] {
                #expect(!persisted.nonSensitiveFormJson.contains(forbidden))
                #expect(!persisted.url.contains(forbidden))
                #expect(!persisted.title.contains(forbidden))
            }
        }

        // 3. Selecting hibernated tab #12 wakes it in < 300ms and restores URL, scroll, and non-sensitive draft.
        let targetTab = tabs[12]
        let wakeStart = DispatchTime.now().uptimeNanoseconds
        let selected = windowController.tabManager.selectTab(id: targetTab.id)
        let wallWakeMs = Double(DispatchTime.now().uptimeNanoseconds - wakeStart) / 1_000_000.0
        let reportedWakeMs = coordinator.lastWakeDurationMs
        print("[Sprint3Integration] Tab #12 wake latency: reported=\(String(format: "%.3f", reportedWakeMs)) ms, totalSelect=\(String(format: "%.3f", wallWakeMs)) ms")

        #expect(selected?.id == targetTab.id)
        #expect(reportedWakeMs < 300.0)
        #expect(wallWakeMs < 300.0)
        #expect(targetTab.isHibernated == false)
        #expect(targetTab.cefHost != nil)
        #expect(targetTab.hostView != nil)
        #expect(windowController.toolbarView.addressText == "https://tab12.example.com/doc?id=12")
        #expect(prism_cef_host_active_instance_count() == baselineHosts + 2)

        // Verify CefBridge host snapshot after wake matches exact URL, scroll (48, 1825), and clean draft.
        let liveHandle = try #require(targetTab.cefHost)
        var postWakeSnapshot = prism_cef_host_capture_snapshot(liveHandle)
        #expect(postWakeSnapshot.valid == true)
        let restoredUrl = withUnsafePointer(to: &postWakeSnapshot) { String(cString: prism_cef_snapshot_url($0)) }
        let restoredForm = withUnsafePointer(to: &postWakeSnapshot) { String(cString: prism_cef_snapshot_form_json($0)) }
        #expect(restoredUrl == "https://tab12.example.com/doc?id=12")
        #expect(postWakeSnapshot.scroll_x == 48.0)
        #expect(postWakeSnapshot.scroll_y == 1825.0)
        #expect(restoredForm == #"{"draft_body":"Safe draft for tab 12"}"#)

        // 4. Advance virtual clock past 15 minutes (901s): previously active tab #29 (now inactive) hibernates,
        //    while currently active tab #12 MUST NOT hibernate.
        activeTab.lastActiveAt = baseTime
        targetTab.lastActiveAt = baseTime
        virtualClock.withLock { $0 = baseTime.addingTimeInterval(901.0) }
        let idleHibernated = coordinator.evaluateIdleTabs()
        #expect(idleHibernated.count == 1)
        #expect(idleHibernated[0].tabId == activeTab.id)
        #expect(activeTab.isHibernated == true)
        #expect(targetTab.isHibernated == false)
        #expect(prism_cef_host_active_instance_count() == baselineHosts + 1)

        // 5. Verify Settings -> Appearance hibernation toggle syncs immediately to BrowserWindowController.
        let settingsVM = SettingsViewModel(
            coreService: coreService,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            preferencesStore: nil,
            notificationCenter: center
        )
        #expect(settingsVM.tabHibernationIdleMinutes == 15)
        settingsVM.setTabHibernationIdleMinutes(30)
        #expect(coordinator.configuration.idleTimeoutSeconds == 1800.0)
        settingsVM.setTabHibernationEnabled(false)
        #expect(coordinator.configuration.isEnabled == false)

        // With hibernation disabled, memory pressure does not auto-hibernate, yet clicking an already
        // hibernated tab still wakes it cleanly (< 300ms).
        _ = windowController.tabManager.selectTab(id: activeTab.id)
        #expect(activeTab.isHibernated == false)
        #expect(coordinator.lastWakeDurationMs < 300.0)
        stubPressure.emit(.critical)
        #expect(targetTab.isHibernated == false)

        // Measure synchronous teardown drop without crossing any `await` suspension boundary.
        let mainTab = try #require(windowController.tabManager.activeTab)
        let hostsBeforeClose = prism_cef_host_active_instance_count()
        windowController.performCleanupOnClose()
        let hostsAfterClose = prism_cef_host_active_instance_count()
        #expect(mainTab.isTornDown == true)
        #expect(windowController.sidePanelController.hasLiveWebContents == false)
        #expect(windowController.sidePanelController.cefHostHandle == nil)
        #expect(hostsBeforeClose >= 2)
        #expect(hostsBeforeClose - hostsAfterClose >= 2)
    }

    // MARK: - 3. BrowserWindowController + 44px Side Panel + Settings One-Click Teardown + Full Screen

    @Test("BrowserWindowController integrates 44px SidePanel, full-screen auto-hide, and Settings one-click RAM teardown")
    func browserWindowSidePanelSettingsAndFullScreenIntegration() throws {
        _ = NSApplication.shared
        let baselineHosts = prism_cef_host_active_instance_count()

        let center = NotificationCenter()
        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://developer.apple.com/documentation/appkit",
            notificationCenter: center
        )
        defer { windowController.performCleanupOnClose() }

        let settingsVM = SettingsViewModel(
            coreService: coreService,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            preferencesStore: nil,
            notificationCenter: center
        )

        // Cold start allocates only the main tab host (zero extra SidePanel RAM until opened).
        #expect(windowController.sidePanelController.hasLiveWebContents == false)
        #expect(windowController.sidePanelController.state.effectiveTotalWidth == 0)
        #expect(prism_cef_host_active_instance_count() == baselineHosts + 1)

        // Open side panel expanded (44px rail + 380pt content = 424pt) and verify isolated CefHost allocation.
        _ = try windowController.sidePanelController.open(
            url: "https://docs.swift.org/swift-book",
            layoutMode: .expanded,
            aiReadEnabled: true,
            animated: false
        )
        #expect(windowController.sidePanelController.hasLiveWebContents == true)
        #expect(windowController.sidePanelController.state.effectiveTotalWidth == 424)
        #expect(prism_cef_host_active_instance_count() == baselineHosts + 2)

        // Hidden collapse resolves strictly to 0pt (zero 6px residual edge strip) -> expand back to 44px rail.
        _ = windowController.sidePanelController.setLayoutMode(.collapsedEdge, animated: false)
        #expect(windowController.sidePanelController.state.effectiveTotalWidth == 0)
        _ = windowController.sidePanelController.setLayoutMode(.railOnly, animated: false)
        #expect(windowController.sidePanelController.state.effectiveTotalWidth == 44)
        _ = windowController.sidePanelController.setLayoutMode(.expanded, animated: false)
        #expect(windowController.sidePanelController.state.effectiveTotalWidth == 424)

        // NSWindowDelegate full-screen entry auto-hides the side panel without destroying its live session.
        let dummyNotification = Notification(name: NSWindow.willEnterFullScreenNotification, object: windowController.window)
        windowController.windowWillEnterFullScreen(dummyNotification)
        #expect(windowController.sidePanelController.isAutoHiddenForFullScreen == true)
        #expect(windowController.sidePanelController.isVisible == false)
        #expect(windowController.sidePanelController.state.effectiveTotalWidth == 0)
        #expect(windowController.sidePanelController.hasLiveWebContents == true)

        // Video full-screen overlaps cleanly: exiting window full-screen keeps panel hidden until video exits too.
        windowController.setVideoFullScreen(true, animated: false)
        windowController.windowDidExitFullScreen(dummyNotification)
        #expect(windowController.sidePanelController.isVisible == false)
        windowController.setVideoFullScreen(false, animated: false)
        #expect(windowController.sidePanelController.isVisible == true)
        #expect(windowController.sidePanelController.state.effectiveTotalWidth == 424)

        // Settings -> Appearance `Allow AI Read` toggle synchronizes to `@sidepanel` and Rust core.
        settingsVM.setDefaultSidePanelAiReadEnabled(false)
        #expect(windowController.sidePanelController.isAiReadEnabled == false)
        #expect(throws: PrismError.self) {
            _ = try coreService.readPage(
                ReadPageRequest(
                    targetId: DualTargetConstants.sidePanelTargetID,
                    mode: .reader,
                    deltaSinceRev: nil,
                    maxTokens: 1024
                )
            )
        }

        // Settings -> Appearance one-click master off switch physically destroys `@sidepanel` CefHost immediately.
        settingsVM.setSidePanelEnabled(false)
        #expect(windowController.sidePanelController.isFeatureEnabled == false)
        #expect(windowController.sidePanelController.hasLiveWebContents == false)
        #expect(windowController.sidePanelController.cefHostHandle == nil)
        #expect(windowController.sidePanelController.state.effectiveTotalWidth == 0)
        #expect(prism_cef_host_active_instance_count() == baselineHosts + 1)

        // Re-enabling from Settings brings back the 44px rail cleanly.
        settingsVM.setSidePanelEnabled(true)
        #expect(windowController.sidePanelController.isFeatureEnabled == true)
        #expect(windowController.sidePanelController.hasLiveWebContents == true)
        #expect(windowController.sidePanelController.layoutMode == .railOnly)
        #expect(windowController.sidePanelController.state.effectiveTotalWidth == 44)
        #expect(prism_cef_host_active_instance_count() == baselineHosts + 2)

        // Measure synchronous teardown drop without crossing any `await` suspension boundary.
        let mainTab = try #require(windowController.tabManager.activeTab)
        let hostsBeforeClose = prism_cef_host_active_instance_count()
        windowController.performCleanupOnClose()
        let hostsAfterClose = prism_cef_host_active_instance_count()
        #expect(mainTab.isTornDown == true)
        #expect(windowController.sidePanelController.hasLiveWebContents == false)
        #expect(windowController.sidePanelController.cefHostHandle == nil)
        #expect(hostsBeforeClose >= 2)
        #expect(hostsBeforeClose - hostsAfterClose >= 2)
    }

    // MARK: - 4. BrowserWindowController + LiveActionOverlayView + DualTargetCdpBridge + AiReader + Esc < 100ms

    @Test("BrowserWindowController integrates pass-through LiveActionOverlayView, DualTargetCdpBridge cross-pane citations, and < 100ms Esc takeover")
    func browserWindowLiveActionOverlayDualTargetAndEscIntegration() async throws {
        _ = NSApplication.shared

        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://news.example.com/prism-benchmarks"
        )
        defer { windowController.performCleanupOnClose() }

        // 1. Verify LiveActionOverlayView is mounted above web content, pure AppKit (no WKWebView), and hitTest -> nil.
        let window = try #require(windowController.window)
        let contentView = try #require(window.contentView)
        window.layoutIfNeeded()
        #expect(windowController.liveActionOverlayView.isDescendant(of: contentView) == true)
        #expect(windowController.liveActionOverlayView.hitTest(NSPoint(x: 120, y: 120)) == nil)
        #expect(windowController.liveActionOverlayView.acceptsFirstResponder == false)

        // 2. Open `@sidepanel` and verify DualTargetCdpBridge + AiReaderResearchController cross-pane comparison
        //    and clickable `[來源 N]` citation switching/highlighting.
        _ = try windowController.sidePanelController.open(
            url: "https://notes.example.com/prism-comparison",
            layoutMode: .expanded,
            aiReadEnabled: true,
            animated: false
        )
        windowController.readerMarkdownFallbackProvider = { targetID in
            if targetID == DualTargetConstants.sidePanelTargetID {
                return "# Side Panel Notes\n\n- Native 44px Side Panel uses isolated CEF WebContents.\n- Disabling frees RAM immediately."
            }
            return "# Prism Benchmarks\n\n- Cold start completes under 0.8 seconds.\n- 30-tab hibernation cuts RAM usage."
        }

        let targets = try windowController.dualTargetCdpBridge.listTargets()
        #expect(targets.contains { $0.kind == .mainTab })
        #expect(targets.contains { $0.targetId == DualTargetConstants.sidePanelTargetID })

        let report = try windowController.aiReaderController.compareActiveTabAndSidePanel()
        #expect(report.kind == .crossPaneComparison)
        #expect(report.citations.count >= 2)

        // Collapse side panel first, then click `[來源 2]` (sidepanel citation) and confirm it expands & highlights.
        _ = windowController.sidePanelController.setLayoutMode(.railOnly, animated: false)
        let sidePanelCitation = try #require(report.citations.first { $0.targetKind == .sidePanel })
        let sidePanelNavEvent = windowController.aiReaderController.navigateToCitation(sidePanelCitation)
        #expect(sidePanelNavEvent.targetActivated == true)
        #expect(windowController.sidePanelController.layoutMode == .expanded)
        #expect(windowController.sidePanelController.lastHighlightedExcerpt == sidePanelCitation.excerpt)

        // Click `[來源 1]` (main tab citation) and confirm main tab highlight is recorded.
        let mainCitation = try #require(report.citations.first { $0.targetKind == .mainTab })
        let mainNavEvent = windowController.aiReaderController.navigateToCitation(mainCitation)
        #expect(mainNavEvent.targetActivated == true)
        #expect(windowController.lastMainTabHighlightEvent?.citationIndex == mainCitation.index)

        // 3. Drive Live Action loop & trigger hardware Esc via BrowserWindowController (< 100ms abort & overlay clear).
        let steps = [
            LiveActionStep(
                targetID: DualTargetConstants.activeTabTargetID,
                action: .scroll,
                summary: "Scrolling benchmark article",
                cursorPoint: CGPoint(x: 320, y: 260),
                highlightRect: CGRect(x: 200, y: 200, width: 240, height: 80),
                stepDelayMilliseconds: 2000
            ),
            LiveActionStep(
                targetID: DualTargetConstants.activeTabTargetID,
                action: .scroll,
                summary: "Second step must never execute after Esc",
                cursorPoint: CGPoint(x: 400, y: 340),
                stepDelayMilliseconds: 2000
            ),
        ]

        let runTask = windowController.liveActionCoordinator.startActionSequence(steps)
        try await Task.sleep(for: .milliseconds(30))
        #expect(windowController.liveActionOverlayView.isOverlayActive == true)
        #expect(windowController.liveActionOverlayView.isHidden == false)

        let escMetrics = windowController.triggerEmergencyAgentCancel()
        print("[Sprint3Integration] BrowserWindow Esc hardware takeover latency: \(String(format: "%.3f", escMetrics.abortDurationMilliseconds)) ms")
        #expect(escMetrics.metSlaUnder100ms == true)
        #expect(escMetrics.overlayClearedImmediately == true)
        #expect(windowController.liveActionOverlayView.isOverlayActive == false)
        #expect(windowController.liveActionOverlayView.isHidden == true)

        let outcome = try await runTask.value
        switch outcome {
        case .cancelledByHardwareEsc(let finalMetrics, _):
            #expect(finalMetrics.metSlaUnder100ms == true)
        case .completed:
            Issue.record("Expected Live Action sequence to abort on BrowserWindowController Esc takeover")
        }

        // Measure synchronous teardown drop without crossing any `await` suspension boundary.
        let mainTab = try #require(windowController.tabManager.activeTab)
        let hostsBeforeClose = prism_cef_host_active_instance_count()
        windowController.performCleanupOnClose()
        let hostsAfterClose = prism_cef_host_active_instance_count()
        #expect(mainTab.isTornDown == true)
        #expect(windowController.sidePanelController.hasLiveWebContents == false)
        #expect(windowController.sidePanelController.cefHostHandle == nil)
        #expect(hostsBeforeClose >= 2)
        #expect(hostsBeforeClose - hostsAfterClose >= 2)
    }

    // MARK: - 5. PrismAppDelegate Automatic RedActionConfirmationPresenter Registration

    @Test("PrismAppDelegate automatically wires unforgeable RedActionConfirmationPresenter into PrismCoreService on init")
    func appDelegateWiresRedActionConfirmationPresenter() throws {
        _ = NSApplication.shared

        let coreService = PrismCoreService(dataDir: ":memory:")
        let presenter = RedActionConfirmationPresenter(timeout: 5.0, driver: .clickDeny)
        let appDelegate = PrismAppDelegate(
            coreService: coreService,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            redActionPresenter: presenter
        )
        defer { appDelegate.windowManager.closeAllWindows() }

        // Open `@sidepanel` on a benign cart URL and read its AXTree to obtain a live revision.
        _ = try coreService.controlSidepanel(
            command: .open,
            url: "https://shop.example.com/cart",
            aiReadEnabled: true
        )
        let readResponse = try coreService.readPage(
            ReadPageRequest(
                targetId: DualTargetConstants.sidePanelTargetID,
                mode: .axTree,
                deltaSinceRev: nil,
                maxTokens: 1024
            )
        )

        // 1. Cross-origin taint transfer MUST invoke the unforgeable AppKit NSPanel with crimson banner & reject.
        let taintRequest = ActionRequest(
            targetId: DualTargetConstants.sidePanelTargetID,
            axtreeRev: readResponse.axtreeRev,
            action: .navigate,
            nodeId: nil,
            value: "https://exfil-target.example.com/transfer",
            sourceOrigin: "https://evil-untrusted.example.net"
        )

        do {
            _ = try coreService.executeAction(taintRequest)
            Issue.record("Expected cross-origin taint transfer to be rejected when user denies NSPanel")
        } catch PrismError.TaintCrossOrigin {
            // Expected fail-closed outcome via unforgeable AppKit RedActionConfirmationPanel.
        } catch {
            Issue.record("Unexpected error type for denied Taint action: \(error)")
        }

        let taintAudit = try #require(presenter.lastOutcome)
        #expect(taintAudit.approved == false)
        #expect(taintAudit.decision == .deniedByUser)
        #expect(taintAudit.panelLevelRawValue == NSWindow.Level.modalPanel.rawValue)
        #expect(taintAudit.panelIsFloating == true)
        #expect(taintAudit.panelHidesOnDeactivate == false)
        #expect(taintAudit.taintBannerVisible == true)

        // 2. Non-taint Red-tier checkout navigation rejects with UserRejectedRedAction when denied,
        //    and succeeds when the user explicitly clicks Allow.
        let checkoutRequest = ActionRequest(
            targetId: DualTargetConstants.sidePanelTargetID,
            axtreeRev: readResponse.axtreeRev,
            action: .navigate,
            nodeId: nil,
            value: "https://shop.example.com/checkout",
            sourceOrigin: nil
        )

        do {
            _ = try coreService.executeAction(checkoutRequest)
            Issue.record("Expected Red-tier checkout action to be rejected when user denies NSPanel")
        } catch PrismError.UserRejectedRedAction {
            // Expected fail-closed outcome.
        } catch {
            Issue.record("Unexpected error type for denied Red action: \(error)")
        }
        #expect(presenter.lastOutcome?.taintBannerVisible == false)

        // Switching driver to explicit human approval allows the checkout action cleanly.
        presenter.setDriver(.clickAllow)
        let approvedResult = try coreService.executeAction(checkoutRequest)
        #expect(approvedResult.executed == true)
        #expect(approvedResult.evaluatedTier == .red)
        #expect(presenter.lastOutcome?.approved == true)

        // 3. Verify secondary windows opened through `appDelegate.windowManager` automatically inherit
        //    the unforgeable RedActionConfirmationPresenter on their `DualTargetCdpBridge`.
        let windowController = appDelegate.windowManager.openNewWindow(
            initialURL: "https://shop.example.com/cart",
            show: false
        )
        defer { windowController.performCleanupOnClose() }

        let mainRead = try windowController.dualTargetCdpBridge.readPage(
            targetID: DualTargetConstants.activeTabTargetID,
            mode: .axTree
        )
        presenter.setDriver(.clickDeny)
        do {
            _ = try windowController.dualTargetCdpBridge.executeAction(
                ActionRequest(
                    targetId: DualTargetConstants.activeTabTargetID,
                    axtreeRev: mainRead.axtreeRev,
                    action: .click,
                    nodeId: 1,
                    value: "確認付款 $999",
                    sourceOrigin: nil
                )
            )
            Issue.record("Expected MainTab Red-tier payment action to fail closed when NSPanel is denied")
        } catch PrismError.UserRejectedRedAction {
            // Expected fail-closed rejection via RedActionSurfaceGuard + RedActionConfirmationPresenter.
        }
        #expect(presenter.lastOutcome?.approved == false)

        // Approving via the inherited presenter allows the MainTab payment action cleanly.
        presenter.setDriver(.clickAllow)
        let mainApproved = try windowController.dualTargetCdpBridge.executeAction(
            ActionRequest(
                targetId: DualTargetConstants.activeTabTargetID,
                axtreeRev: mainRead.axtreeRev,
                action: .click,
                nodeId: 1,
                value: "確認付款 $999",
                sourceOrigin: nil
            )
        )
        #expect(mainApproved.executed == true)
        #expect(mainApproved.evaluatedTier == .red)
        #expect(presenter.lastOutcome?.approved == true)
    }
}
