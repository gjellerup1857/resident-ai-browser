import AppKit
import CefBridge
import Foundation
import PrismAppCore
import PrismCoreBindings
import PrismCoreService
import PrismSecurity
import Testing

@Suite("Native 44px Side Panel Rail Tests", .serialized)
@MainActor
struct SidePanelRailTests {

    // MARK: - Helper

    private func readRawHostURL(_ handle: OpaquePointer?) -> String {
        guard let handle else { return "" }
        var buffer = [CChar](repeating: 0, count: Int(PRISM_CEF_MAX_URL_LEN))
        let count = prism_cef_host_copy_current_url(handle, &buffer, buffer.count)
        guard count > 0 else { return "" }
        return buffer.withUnsafeBufferPointer { ptr in
            String(cString: ptr.baseAddress!)
        }
    }

    private func readRawHostTargetID(_ handle: OpaquePointer?) -> String {
        guard let handle else { return "" }
        var buffer = [CChar](repeating: 0, count: 128)
        let count = prism_cef_host_copy_target_id(handle, &buffer, buffer.count)
        guard count > 0 else { return "" }
        return buffer.withUnsafeBufferPointer { ptr in
            String(cString: ptr.baseAddress!)
        }
    }

    // MARK: - 1. Full Layout Lifecycle & Physical Teardown Zero-Leak Proof

    @Test("Open -> 44px rail -> 6px collapsed edge -> expand -> close physically destroys CefHost with zero active instances remaining")
    func layoutLifecycleAndPhysicalTeardownZeroLeaks() throws {
        _ = NSApplication.shared
        let baselineHosts = prism_cef_host_active_instance_count()

        let coreService = PrismCoreService(dataDir: ":memory:")
        let notificationCenter = NotificationCenter()
        let controller = SidePanelController(
            coreService: coreService,
            isFeatureEnabled: true,
            initialLayoutMode: .disabled,
            initialAiReadEnabled: true,
            notificationCenter: notificationCenter
        )
        defer { controller.teardown() }

        // Initial disabled state: 0pt width, no live CefHost.
        #expect(controller.layoutMode == .disabled)
        #expect(controller.hasLiveWebContents == false)
        #expect(controller.cefHostHandle == nil)
        #expect(controller.isVisible == false)
        #expect(controller.railView.currentWidthConstant == 0)
        #expect(prism_cef_host_active_instance_count() == baselineHosts)

        // 1. Open into 44px right-docked permanent rail.
        let openResult = try controller.open(
            url: "https://chatgpt.com",
            layoutMode: .railOnly,
            aiReadEnabled: true
        )
        #expect(openResult.isOpen == true)
        #expect(controller.layoutMode == .railOnly)
        #expect(controller.hasLiveWebContents == true)
        #expect(controller.isVisible == true)
        #expect(controller.railView.currentWidthConstant == SidePanelMetrics.railWidth)
        #expect(controller.railView.currentWidthConstant == 44)
        #expect(controller.railView.isRailVisible == true)
        #expect(controller.railView.isContentPaneVisible == false)
        #expect(controller.railView.isCollapsedEdgeVisible == false)
        #expect(prism_cef_host_active_instance_count() == baselineHosts + 1)

        let liveHandle = try #require(controller.cefHostHandle)
        #expect(prism_cef_host_target_kind(liveHandle) == .sidePanel)
        #expect(readRawHostTargetID(liveHandle) == "@sidepanel")

        // 2. Collapse to 6px right-edge handle (preserves live WebContents).
        #expect(controller.setLayoutMode(.collapsedEdge) == true)
        #expect(controller.layoutMode == .collapsedEdge)
        #expect(controller.railView.currentWidthConstant == 6)
        #expect(controller.railView.isCollapsedEdgeVisible == true)
        #expect(controller.railView.isRailVisible == false)
        #expect(controller.railView.isContentPaneVisible == false)
        #expect(controller.hasLiveWebContents == true)
        #expect(controller.cefHostHandle == liveHandle)
        #expect(prism_cef_host_active_instance_count() == baselineHosts + 1)

        // Clicking the 6px collapsed edge handle restores the previous 44px rail mode.
        controller.railView.simulateCollapsedEdgeClick()
        #expect(controller.layoutMode == .railOnly)
        #expect(controller.railView.currentWidthConstant == 44)

        // 3. Expand to 44px rail + default 380pt resizable content pane (total 424pt).
        #expect(controller.setLayoutMode(.expanded) == true)
        #expect(controller.layoutMode == .expanded)
        #expect(controller.contentWidth == 380)
        #expect(controller.railView.currentWidthConstant == 424)
        #expect(controller.railView.isRailVisible == true)
        #expect(controller.railView.isContentPaneVisible == true)
        #expect(controller.railView.mountedWebContentView === controller.hostView)

        // Content width clamping within 280...640pt.
        controller.setContentWidth(120)
        #expect(controller.contentWidth == 280)
        #expect(controller.railView.currentWidthConstant == 324)

        controller.setContentWidth(900)
        #expect(controller.contentWidth == 640)
        #expect(controller.railView.currentWidthConstant == 684)

        controller.setContentWidth(400)
        #expect(controller.contentWidth == 400)
        #expect(controller.railView.currentWidthConstant == 444)

        // Collapse from expanded -> 6px edge -> click restores expanded (444pt).
        controller.toggleCollapsedEdge()
        #expect(controller.layoutMode == .collapsedEdge)
        #expect(controller.railView.currentWidthConstant == 6)
        controller.railView.simulateCollapsedEdgeClick()
        #expect(controller.layoutMode == .expanded)
        #expect(controller.railView.currentWidthConstant == 444)

        // 4. Close -> physical teardown (`prism_cef_host_teardown_webcontents` + `destroy`) -> zero leaks.
        controller.close()
        #expect(controller.layoutMode == .disabled)
        #expect(controller.hasLiveWebContents == false)
        #expect(controller.cefHostHandle == nil)
        #expect(controller.hostView == nil)
        #expect(controller.currentUrl == nil)
        #expect(controller.isVisible == false)
        #expect(controller.railView.currentWidthConstant == 0)
        #expect(controller.railView.mountedWebContentView == nil)
        #expect(controller.railView.webContentHostSlot.subviews.isEmpty == true)
        #expect(prism_cef_host_active_instance_count() == baselineHosts)

        let rustTargetsAfterClose = try coreService.listTargets()
        #expect(rustTargetsAfterClose.contains(where: { $0.targetId == "@sidepanel" }) == false)

        // 5. Re-open and disable via Settings master toggle (`isFeatureEnabled = false`) -> immediate physical teardown.
        _ = try controller.open(url: "https://claude.ai", layoutMode: .expanded)
        #expect(prism_cef_host_active_instance_count() == baselineHosts + 1)

        SidePanelPreferencesBroadcast.postFeatureEnabledChanged(false, center: notificationCenter)
        #expect(controller.isFeatureEnabled == false)
        #expect(controller.layoutMode == .disabled)
        #expect(controller.hasLiveWebContents == false)
        #expect(controller.cefHostHandle == nil)
        #expect(prism_cef_host_active_instance_count() == baselineHosts)
    }

    // MARK: - 2. Pure Native AppKit Hierarchy & Dual-Host Isolation + Ad Blocking

    @Test("Main tab and @sidepanel own separate CefHostHandles and NSViews, use pure AppKit .sidebar vibrancy, and independently block DoubleClick/YouTube ads")
    func dualHostIsolationPureAppKitAndIndependentAdBlocking() throws {
        _ = NSApplication.shared
        let baselineHosts = prism_cef_host_active_instance_count()

        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://www.youtube.com/watch?v=mainVideo"
        )
        let sidePanel = SidePanelController(
            coreService: coreService,
            isFeatureEnabled: true,
            initialLayoutMode: .disabled,
            notificationCenter: NotificationCenter()
        )
        defer {
            sidePanel.teardown()
            windowController.performCleanupOnClose()
        }

        // Attach via Sprint 3 SidePanelSlotProviding hook on BrowserWindowController.
        windowController.attachSidePanelSlot(sidePanel)
        _ = try sidePanel.open(
            url: "https://www.youtube.com/watch?v=sidePanelVideo",
            layoutMode: .expanded
        )

        // Verify live AppKit AutoLayout resolves exact geometry inside NSWindow across all modes.
        let windowContent = try #require(windowController.window?.contentView)
        windowContent.layoutSubtreeIfNeeded()
        #expect(sidePanel.railView.frame.width == 424)

        #expect(sidePanel.setLayoutMode(.railOnly) == true)
        windowContent.layoutSubtreeIfNeeded()
        #expect(sidePanel.railView.frame.width == 44)

        #expect(sidePanel.setLayoutMode(.collapsedEdge) == true)
        windowContent.layoutSubtreeIfNeeded()
        #expect(sidePanel.railView.frame.width == 6)

        #expect(sidePanel.setLayoutMode(.expanded) == true)
        windowContent.layoutSubtreeIfNeeded()
        #expect(sidePanel.railView.frame.width == 424)

        #expect(prism_cef_host_active_instance_count() == baselineHosts + 2)

        let mainTab = try #require(windowController.tabManager.activeTab)
        let mainHandle = try #require(mainTab.cefHost)
        let sideHandle = try #require(sidePanel.cefHostHandle)
        let mainView = try #require(mainTab.hostView)
        let sideView = try #require(sidePanel.hostView)

        // Strictly isolated CEF handles, target kinds, and native AppKit NSViews.
        #expect(mainHandle != sideHandle)
        #expect(mainView !== sideView)
        #expect(prism_cef_host_target_kind(mainHandle) == .mainTab)
        #expect(prism_cef_host_target_kind(sideHandle) == .sidePanel)
        #expect(readRawHostTargetID(sideHandle) == "@sidepanel")

        // Verify pure AppKit NSVisualEffectView (.sidebar) and zero WKWebView anywhere in SidePanelRailView.
        var foundSidebarVibrancy = false
        var foundWebView = false
        var stack: [NSView] = [sidePanel.railView]
        while let current = stack.popLast() {
            if let vev = current as? NSVisualEffectView, vev.material == .sidebar {
                foundSidebarVibrancy = true
            }
            let className = NSStringFromClass(type(of: current))
            if className.contains("WKWebView") || className.contains("WebView") {
                foundWebView = true
            }
            stack.append(contentsOf: current.subviews)
        }
        #expect(foundSidebarVibrancy == true)
        #expect(foundWebView == false)

        // Verify independent navigation histories (navigating @sidepanel never mutates main tab).
        _ = try sidePanel.navigate(to: "https://example.com/side-docs")
        #expect(sidePanel.currentUrl == "https://example.com/side-docs")
        #expect(sidePanel.state.canGoBack == true)
        #expect(mainTab.url == "https://www.youtube.com/watch?v=mainVideo")
        #expect(mainTab.canGoBack == false)

        #expect(sidePanel.goBack() == true)
        #expect(sidePanel.currentUrl == "https://www.youtube.com/watch?v=sidePanelVideo")
        #expect(mainTab.url == "https://www.youtube.com/watch?v=mainVideo")

        // Synchronous OnBeforeResourceLoad ad blocking on @sidepanel (DoubleClick + YouTube ads blocked; live stream heartbeat allowed).
        let doubleClickAd = sidePanel.evaluateSubresourceRequest(
            requestURL: "https://googleads.g.doubleclick.net/pagead/ads?client=ca-pub-555",
            resourceType: "script"
        )
        let youtubeAd = sidePanel.evaluateSubresourceRequest(
            requestURL: "https://www.youtube.com/api/stats/ads?adformat=15_2_1",
            resourceType: "xhr"
        )
        let youtubeLiveHeartbeat = sidePanel.evaluateSubresourceRequest(
            requestURL: "https://www.youtube.com/youtubei/v1/player/heartbeat?live=1",
            resourceType: "xhr"
        )

        #expect(doubleClickAd.block == true)
        #expect(youtubeAd.block == true)
        #expect(youtubeLiveHeartbeat.block == false)
        #expect(sidePanel.blockedRequestCount == 2)
        #expect(sidePanel.railView.displayedBlockedCount == 2)
        #expect(mainTab.blockedCount == 0)

        // Closing side panel tears down only @sidepanel without touching the live main tab.
        sidePanel.close()
        #expect(prism_cef_host_active_instance_count() == baselineHosts + 1)
        #expect(mainTab.isTornDown == false)
        #expect(sidePanel.hasLiveWebContents == false)

        windowController.performCleanupOnClose()
        #expect(prism_cef_host_active_instance_count() == baselineHosts)
    }

    // MARK: - 3. Allow AI Read Gate -> Rust `PrismError.SidePanelAiDisabled`

    @Test("Allow AI Read = false causes Rust PrismCoreService.readPage(@sidepanel) to fail with SidePanelAiDisabled; enabling succeeds")
    func allowAiReadGateSynchronizesWithRustEngine() throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let controller = SidePanelController(
            coreService: coreService,
            isFeatureEnabled: true,
            initialLayoutMode: .disabled,
            initialAiReadEnabled: false,
            notificationCenter: NotificationCenter()
        )
        defer { controller.teardown() }

        let openResult = try controller.open(
            url: "https://docs.example.com/prism-architecture",
            layoutMode: .expanded,
            aiReadEnabled: false
        )
        #expect(openResult.aiReadEnabled == false)
        #expect(controller.isAiReadEnabled == false)
        #expect(controller.railView.isAiReadToggleOn == false)
        #expect(controller.railView.aiReadButtonTitle == "AI Read: OFF")

        // Rust MUST reject readPage("@sidepanel") with PrismError.SidePanelAiDisabled.
        let readRequest = ReadPageRequest(
            targetId: "@sidepanel",
            mode: .reader,
            deltaSinceRev: nil,
            maxTokens: 1024
        )
        do {
            _ = try coreService.readPage(readRequest)
            Issue.record("Expected PrismError.SidePanelAiDisabled when Allow AI Read is disabled")
        } catch let error as PrismError {
            if case .SidePanelAiDisabled = error {
                // Expected hard security gate from Rust PrismEngine.
            } else {
                Issue.record("Expected PrismError.SidePanelAiDisabled, got \(error)")
            }
        }

        // Toggle Allow AI Read ON via AppKit button interaction -> synchronizes Rust & allows readPage.
        controller.railView.simulateAiReadToggleClick()
        #expect(controller.isAiReadEnabled == true)
        #expect(controller.railView.isAiReadToggleOn == true)
        #expect(controller.railView.aiReadButtonTitle == "AI Read: ON")

        let readResponse = try coreService.readPage(readRequest)
        #expect(readResponse.targetId == "@sidepanel")
        #expect(!readResponse.content.isEmpty)

        // Toggle back OFF explicitly -> rejected again.
        let disabledResult = try controller.setAiReadEnabled(false)
        #expect(disabledResult.aiReadEnabled == false)
        #expect(controller.railView.isAiReadToggleOn == false)

        do {
            _ = try coreService.readPage(readRequest)
            Issue.record("Expected PrismError.SidePanelAiDisabled after disabling Allow AI Read")
        } catch let error as PrismError {
            if case .SidePanelAiDisabled = error {
                // Expected.
            } else {
                Issue.record("Expected PrismError.SidePanelAiDisabled, got \(error)")
            }
        }
    }

    // MARK: - 4. Dual Full-Screen Auto-Hide State Machine (macOS Window + YouTube Video)

    @Test("macOS window full-screen and YouTube video full-screen auto-hide side panel without destroying content and restore only when both exit")
    func dualFullScreenAutoHideStateMachine() throws {
        _ = NSApplication.shared
        let baselineHosts = prism_cef_host_active_instance_count()

        let coreService = PrismCoreService(dataDir: ":memory:")
        let controller = SidePanelController(
            coreService: coreService,
            isFeatureEnabled: true,
            initialLayoutMode: .disabled,
            notificationCenter: NotificationCenter()
        )
        defer { controller.teardown() }

        _ = try controller.open(
            url: "https://www.notion.so/workspace",
            layoutMode: .expanded
        )
        let originalHandle = try #require(controller.cefHostHandle)
        #expect(controller.isVisible == true)
        #expect(controller.railView.currentWidthConstant == 424)

        // Enter macOS native window full screen -> hidden, width 0, WebContents preserved.
        controller.setWindowFullScreen(true)
        #expect(controller.isAutoHiddenForFullScreen == true)
        #expect(controller.isVisible == false)
        #expect(controller.railView.isHidden == true)
        #expect(controller.railView.currentWidthConstant == 0)
        #expect(controller.hasLiveWebContents == true)
        #expect(controller.cefHostHandle == originalHandle)
        #expect(controller.currentUrl == "https://www.notion.so/workspace")

        // Also enter YouTube HTML5 video full screen while in window full screen -> remains hidden.
        controller.setVideoFullScreen(true)
        #expect(controller.isAutoHiddenForFullScreen == true)
        #expect(controller.isVisible == false)
        #expect(controller.railView.currentWidthConstant == 0)

        // Exit video full screen while window is still full screen -> MUST remain hidden.
        controller.setVideoFullScreen(false)
        #expect(controller.isAutoHiddenForFullScreen == true)
        #expect(controller.isVisible == false)
        #expect(controller.railView.isHidden == true)
        #expect(controller.railView.currentWidthConstant == 0)

        // Exit window full screen -> both exited, restores exact prior expanded layout & live session.
        controller.setWindowFullScreen(false)
        #expect(controller.isAutoHiddenForFullScreen == false)
        #expect(controller.isVisible == true)
        #expect(controller.railView.isHidden == false)
        #expect(controller.layoutMode == .expanded)
        #expect(controller.railView.currentWidthConstant == 424)
        #expect(controller.hasLiveWebContents == true)
        #expect(controller.cefHostHandle == originalHandle)
        #expect(controller.currentUrl == "https://www.notion.so/workspace")

        // Standalone YouTube video full screen while in 44px railOnly mode.
        #expect(controller.setLayoutMode(.railOnly) == true)
        #expect(controller.railView.currentWidthConstant == 44)

        controller.setVideoFullScreen(true)
        #expect(controller.isVisible == false)
        #expect(controller.railView.isHidden == true)
        #expect(controller.railView.currentWidthConstant == 0)
        #expect(controller.hasLiveWebContents == true)

        controller.setVideoFullScreen(false)
        #expect(controller.isVisible == true)
        #expect(controller.railView.isHidden == false)
        #expect(controller.layoutMode == .railOnly)
        #expect(controller.railView.currentWidthConstant == 44)

        // Disabling feature during full screen MUST physically destroy CefHost and stay closed after exit.
        controller.setWindowFullScreen(true)
        #expect(controller.setFeatureEnabled(false) == true)
        #expect(controller.hasLiveWebContents == false)
        #expect(prism_cef_host_active_instance_count() == baselineHosts)

        controller.setWindowFullScreen(false)
        #expect(controller.isVisible == false)
        #expect(controller.layoutMode == .disabled)
        #expect(controller.hasLiveWebContents == false)
        #expect(prism_cef_host_active_instance_count() == baselineHosts)
    }

    // MARK: - 5. Zero-AI Banking Domain Hard Block in `@sidepanel`

    @Test("Navigating or opening @sidepanel to Zero-AI banking domains is blocked by Rust PrismEngine without loading into CefHost")
    func zeroAiBankingDomainBlockedWithoutLoading() throws {
        _ = NSApplication.shared
        let baselineHosts = prism_cef_host_active_instance_count()

        let coreService = PrismCoreService(dataDir: ":memory:")
        let controller = SidePanelController(
            coreService: coreService,
            isFeatureEnabled: true,
            initialLayoutMode: .disabled,
            notificationCenter: NotificationCenter()
        )
        defer { controller.teardown() }

        // Scenario A: Opening directly to a Zero-AI banking URL must fail BEFORE creating any CefHost.
        do {
            _ = try controller.open(url: "https://online.chase.com/dashboard", layoutMode: .expanded)
            Issue.record("Expected PrismError.ZeroAiDomain when opening @sidepanel to chase.com")
        } catch let error as PrismError {
            if case .ZeroAiDomain = error {
                // Expected.
            } else {
                Issue.record("Expected PrismError.ZeroAiDomain, got \(error)")
            }
        }
        #expect(controller.hasLiveWebContents == false)
        #expect(controller.cefHostHandle == nil)
        #expect(prism_cef_host_active_instance_count() == baselineHosts)

        // Scenario B: Open a safe URL, then attempt to navigate to US & Taiwan Zero-AI banking domains.
        _ = try controller.open(url: "https://notes.example.com/research", layoutMode: .expanded)
        #expect(controller.currentUrl == "https://notes.example.com/research")
        #expect(readRawHostURL(controller.cefHostHandle) == "https://notes.example.com/research")

        let blockedBanks = [
            "https://online.chase.com/web/auth/dashboard",
            "https://www.esunbank.com.tw/bank/personal",
            "https://www.cathaybk.com.tw/cathaybk/",
        ]

        for bankURL in blockedBanks {
            do {
                _ = try controller.navigate(to: bankURL)
                Issue.record("Expected PrismError.ZeroAiDomain for \(bankURL)")
            } catch let error as PrismError {
                if case .ZeroAiDomain = error {
                    // Expected hard Zero-AI block from Rust.
                } else {
                    Issue.record("Expected PrismError.ZeroAiDomain for \(bankURL), got \(error)")
                }
            }

            // Previous safe page must remain loaded; bank URL must NEVER reach CefHost.
            #expect(controller.currentUrl == "https://notes.example.com/research")
            #expect(readRawHostURL(controller.cefHostHandle) == "https://notes.example.com/research")
            #expect(controller.railView.displayedErrorMessage != nil)
        }

        // Submitting a safe URL succeeds and clears the error banner.
        controller.railView.simulateAddressSubmit("example.org/docs")
        #expect(controller.currentUrl == "https://example.org/docs")
        #expect(readRawHostURL(controller.cefHostHandle) == "https://example.org/docs")
        #expect(controller.railView.displayedErrorMessage == nil)
    }

    // MARK: - 6. Built-In & Custom Pinned Apps + Citation Reveal

    @Test("Built-in and custom pinned apps navigate independently and citation reveal expands @sidepanel")
    func pinnedAppsAndCitationReveal() throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let controller = SidePanelController(
            coreService: coreService,
            isFeatureEnabled: true,
            initialLayoutMode: .disabled,
            notificationCenter: NotificationCenter()
        )
        defer { controller.teardown() }

        #expect(controller.pinnedApps.count == 3)
        #expect(controller.railView.renderedPinnedAppCount == 3)

        let customApp = controller.addCustomPinnedApp(
            title: "Swift Docs",
            url: "swift.org/documentation",
            symbolName: "swift"
        )
        #expect(customApp.url == "https://swift.org/documentation")
        #expect(controller.pinnedApps.count == 4)
        #expect(controller.railView.renderedPinnedAppCount == 4)

        let selectedResult = try controller.selectPinnedApp(id: customApp.id)
        #expect(selectedResult.isOpen == true)
        #expect(controller.layoutMode == .expanded)
        #expect(controller.currentUrl == "https://swift.org/documentation")
        #expect(controller.state.activePinnedAppID == customApp.id)

        // Collapse to 44px rail, then invoke citation reveal from @agent-ui.
        #expect(controller.setLayoutMode(.railOnly) == true)
        var capturedExcerpt: String?
        controller.onHighlightExcerpt = { capturedExcerpt = $0 }

        controller.revealForCitation(excerpt: "Strict Concurrency Checking")
        #expect(controller.layoutMode == .expanded)
        #expect(controller.lastHighlightedExcerpt == "Strict Concurrency Checking")
        #expect(capturedExcerpt == "Strict Concurrency Checking")
    }

    // MARK: - 7. History Navigation Rollback on Rust Guard Rejection (`goBack` / `goForward`)

    @Test("goBack() and goForward() roll back CefHost and preserve currentUrl when Rust rejects with ZeroAiDomain or TaintCrossOrigin")
    func historyNavigationRollsBackCefAndStateWhenRejectedByRust() async throws {
        _ = NSApplication.shared

        let coreService = PrismCoreService(dataDir: ":memory:")
        let authGate = LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated))
        let controller = SidePanelController(
            coreService: coreService,
            isFeatureEnabled: true,
            initialLayoutMode: .disabled,
            notificationCenter: NotificationCenter()
        )
        defer { controller.teardown() }

        // 1. Temporarily allowlist `online.chase.com` under Expert Mode, visit it, navigate to a safe page,
        //    then revert to Safe-by-Default and attempt `goBack()`.
        var allowlistedPolicy = coreService.getSecurityPolicy()
        allowlistedPolicy.userAllowlistDomains = ["online.chase.com"]
        try await coreService.updateSecurityPolicyWithHumanAuth(
            config: allowlistedPolicy,
            authGate: authGate,
            reason: "Test allowlist for history rollback verification"
        )

        _ = try controller.open(url: "https://online.chase.com/dashboard", layoutMode: .expanded)
        _ = try controller.navigate(to: "https://docs.example.com/safe")
        #expect(controller.currentUrl == "https://docs.example.com/safe")
        #expect(controller.state.canGoBack == true)

        // Auto-revert back to Safe-by-Default so `online.chase.com` is Zero-AI blocked again.
        coreService.revertToSafeDefaultSecurityPolicy()

        var observedUrlsDuringGoBack: [String?] = []
        controller.onStateChanged = { snapshot in
            observedUrlsDuringGoBack.append(snapshot.currentUrl)
        }

        let backSucceeded = controller.goBack()
        #expect(backSucceeded == false)
        #expect(controller.currentUrl == "https://docs.example.com/safe")
        #expect(readRawHostURL(controller.cefHostHandle) == "https://docs.example.com/safe")
        #expect(controller.state.canGoBack == true)
        #expect(controller.state.canGoForward == false)
        #expect(controller.railView.displayedErrorMessage != nil)
        #expect(observedUrlsDuringGoBack.contains("https://online.chase.com/dashboard") == false)
        if case .ZeroAiDomain = controller.lastNavigationError {
            // Expected Zero-AI rejection.
        } else {
            Issue.record("Expected PrismError.ZeroAiDomain on rejected goBack, got \(String(describing: controller.lastNavigationError))")
        }

        // 2. Verify symmetric rollback for `goForward()` when forward history entry becomes Zero-AI blocked.
        try await coreService.updateSecurityPolicyWithHumanAuth(
            config: allowlistedPolicy,
            authGate: authGate,
            reason: "Re-enable allowlist to prepare forward history entry"
        )
        _ = try controller.navigate(to: "https://online.chase.com/statements")
        #expect(controller.goBack() == true)
        #expect(controller.currentUrl == "https://docs.example.com/safe")
        #expect(controller.state.canGoForward == true)

        coreService.revertToSafeDefaultSecurityPolicy()

        var observedUrlsDuringGoForward: [String?] = []
        controller.onStateChanged = { snapshot in
            observedUrlsDuringGoForward.append(snapshot.currentUrl)
        }

        let forwardSucceeded = controller.goForward()
        #expect(forwardSucceeded == false)
        #expect(controller.currentUrl == "https://docs.example.com/safe")
        #expect(readRawHostURL(controller.cefHostHandle) == "https://docs.example.com/safe")
        #expect(controller.state.canGoForward == true)
        #expect(observedUrlsDuringGoForward.contains("https://online.chase.com/statements") == false)
        if case .ZeroAiDomain = controller.lastNavigationError {
            // Expected Zero-AI rejection.
        } else {
            Issue.record("Expected PrismError.ZeroAiDomain on rejected goForward, got \(String(describing: controller.lastNavigationError))")
        }

        // 3. Verify TaintTracker cross-origin rejection rolls back `goBack()` cleanly when fail-closed.
        let taintCore = PrismCoreService(dataDir: ":memory:") // nil prompt handler -> fail-closed
        let taintController = SidePanelController(
            coreService: taintCore,
            isFeatureEnabled: true,
            initialLayoutMode: .disabled,
            initialAiReadEnabled: true,
            notificationCenter: NotificationCenter()
        )
        defer { taintController.teardown() }

        _ = try taintController.open(url: "https://alpha.example.com/article", layoutMode: .expanded)
        _ = try taintController.navigate(to: "https://beta.example.com/workspace")
        #expect(taintController.currentUrl == "https://beta.example.com/workspace")

        // Reading `@sidepanel` records `beta.example.com` in Rust's stateful TaintTracker.
        _ = try taintCore.readPage(
            ReadPageRequest(
                targetId: "@sidepanel",
                mode: .reader,
                deltaSinceRev: nil,
                maxTokens: 512
            )
        )

        // Going back to a different origin (`alpha.example.com`) triggers cross-origin taint prompt;
        // fail-closed handler denies it, so `goBack()` must roll back CEF and return `false`.
        let taintedBack = taintController.goBack()
        #expect(taintedBack == false)
        #expect(taintController.currentUrl == "https://beta.example.com/workspace")
        #expect(readRawHostURL(taintController.cefHostHandle) == "https://beta.example.com/workspace")
        if case .TaintCrossOrigin = taintController.lastNavigationError {
            // Expected cross-origin taint rejection.
        } else {
            Issue.record("Expected PrismError.TaintCrossOrigin on tainted goBack, got \(String(describing: taintController.lastNavigationError))")
        }

        // Verify immediate synchronous teardown deltas (no suspension across `await`) so concurrent
        // suites cannot race the global active host counter.
        let beforeTaintTeardown = prism_cef_host_active_instance_count()
        taintController.teardown()
        #expect(taintController.hasLiveWebContents == false)
        #expect(taintController.cefHostHandle == nil)
        #expect(prism_cef_host_active_instance_count() == beforeTaintTeardown - 1)

        let beforeControllerTeardown = prism_cef_host_active_instance_count()
        controller.teardown()
        #expect(controller.hasLiveWebContents == false)
        #expect(controller.cefHostHandle == nil)
        #expect(prism_cef_host_active_instance_count() == beforeControllerTeardown - 1)
    }

    @Test("SidePanelController cleans up NotificationCenter observers and CefHost safely on dealloc without explicit teardown")
    func observerAndHostCleanupOnDealloc() throws {
        _ = NSApplication.shared
        let baselineHosts = prism_cef_host_active_instance_count()
        let customCenter = NotificationCenter()

        do {
            let coreService = PrismCoreService(dataDir: ":memory:")
            let transient = SidePanelController(
                coreService: coreService,
                isFeatureEnabled: true,
                initialLayoutMode: .disabled,
                notificationCenter: customCenter
            )
            _ = try transient.open(url: "https://example.com/ephemeral", layoutMode: .expanded)
            #expect(prism_cef_host_active_instance_count() == baselineHosts + 1)
            // Deliberately drop without calling `teardown()`.
        }

        #expect(prism_cef_host_active_instance_count() == baselineHosts)
        // Posting broadcasts after deallocation must be a safe no-op.
        SidePanelPreferencesBroadcast.postFeatureEnabledChanged(false, center: customCenter)
        SidePanelPreferencesBroadcast.postDefaultAiReadChanged(false, center: customCenter)
    }
}
