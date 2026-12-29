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

    // MARK: - 1. Full Layout Lifecycle (0pt Hidden — No 6px Residual Strip) & Physical Teardown Zero-Leak Proof

    @Test("Open -> 44px rail -> 0pt hidden (zero 6px residual strip) -> expand -> close physically destroys CefHost with zero active instances remaining")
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

        // Initial disabled state: 0pt width, no live CefHost, no border/strip residue.
        #expect(controller.layoutMode == .disabled)
        #expect(controller.hasLiveWebContents == false)
        #expect(controller.cefHostHandle == nil)
        #expect(controller.isVisible == false)
        #expect(controller.railView.currentWidthConstant == 0)
        #expect(controller.railView.isHidden == true)
        #expect(controller.railView.isCollapsedEdgeVisible == false)
        #expect(controller.railView.isLeadingBorderVisible == false)
        #expect(prism_cef_host_active_instance_count() == baselineHosts)

        // 1. Open into 44px right-docked permanent rail (content collapsed -> `<` icon).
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
        #expect(controller.railView.expandToggleSymbolName == "chevron.left")
        #expect(prism_cef_host_active_instance_count() == baselineHosts + 1)

        let liveHandle = try #require(controller.cefHostHandle)
        #expect(prism_cef_host_target_kind(liveHandle) == .sidePanel)
        #expect(readRawHostTargetID(liveHandle) == "@sidepanel")

        // 2. Hidden collapsed mode (.collapsedEdge / .hidden) MUST be strictly 0pt width
        //    with zero 6px strip and zero 1px border residue while preserving live WebContents.
        #expect(SidePanelMetrics.collapsedEdgeWidth == 0)
        #expect(controller.setLayoutMode(.collapsedEdge) == true)
        #expect(controller.layoutMode == .collapsedEdge)
        #expect(controller.state.effectiveTotalWidth == 0)
        #expect(controller.railView.currentWidthConstant == 0)
        #expect(controller.railView.isHidden == true)
        #expect(controller.railView.isCollapsedEdgeVisible == false)
        #expect(controller.railView.isRailVisible == false)
        #expect(controller.railView.isContentPaneVisible == false)
        #expect(controller.railView.isLeadingBorderVisible == false)
        #expect(controller.hasLiveWebContents == true)
        #expect(controller.cefHostHandle == liveHandle)
        #expect(prism_cef_host_active_instance_count() == baselineHosts + 1)

        // Restoring from hidden returns to the previous 44px rail mode.
        controller.toggleCollapsedEdge()
        #expect(controller.layoutMode == .railOnly)
        #expect(controller.railView.currentWidthConstant == 44)
        #expect(controller.railView.isRailVisible == true)

        // 3. Expand to 44px rail + default 380pt resizable content pane (total 424pt, `>` icon).
        #expect(controller.setLayoutMode(.expanded) == true)
        #expect(controller.layoutMode == .expanded)
        #expect(controller.contentWidth == 380)
        #expect(controller.railView.currentWidthConstant == 424)
        #expect(controller.railView.isRailVisible == true)
        #expect(controller.railView.isContentPaneVisible == true)
        #expect(controller.railView.isHeaderBarVisible == false)
        #expect(controller.railView.expandToggleSymbolName == "chevron.right")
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

        // Hide from expanded -> strictly 0pt -> restore returns to expanded (444pt).
        controller.toggleCollapsedEdge()
        #expect(controller.layoutMode == .collapsedEdge)
        #expect(controller.railView.currentWidthConstant == 0)
        #expect(controller.railView.isCollapsedEdgeVisible == false)
        controller.toggleCollapsedEdge()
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
        #expect(controller.railView.isLeadingBorderVisible == false)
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
        #expect(controller.railView.currentWidthConstant == 0)
        #expect(prism_cef_host_active_instance_count() == baselineHosts)
    }

    // MARK: - 2. Pure Native AppKit Hierarchy & Dual-Host Isolation + Ad Blocking

    @Test("Main tab and @sidepanel own separate CefHostHandles and NSViews, use pure AppKit .sidebar vibrancy, have no header bar, and independently block ads")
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
        #expect(sidePanel.railView.isHeaderBarVisible == false)
        // Webpage slot starts flush at the top of the content pane (no 38pt header bar).
        let slotFrame = sidePanel.railView.webContentSlotFrameInPane
        #expect(slotFrame.height == sidePanel.railView.frame.height)

        #expect(sidePanel.setLayoutMode(.railOnly) == true)
        windowContent.layoutSubtreeIfNeeded()
        #expect(sidePanel.railView.frame.width == 44)

        // Collapsed/hidden mode MUST resolve to strictly 0pt width (no 6px residual bar).
        #expect(sidePanel.setLayoutMode(.collapsedEdge) == true)
        windowContent.layoutSubtreeIfNeeded()
        #expect(sidePanel.railView.frame.width == 0)
        #expect(sidePanel.railView.isHidden == true)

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

        // Verify pure AppKit NSVisualEffectView (.sidebar), zero WKWebView, and zero NSTextField address bar.
        var foundSidebarVibrancy = false
        var foundWebView = false
        var foundAddressField = false
        var stack: [NSView] = [sidePanel.railView]
        while let current = stack.popLast() {
            if let vev = current as? NSVisualEffectView, vev.material == .sidebar {
                foundSidebarVibrancy = true
            }
            if current.accessibilityIdentifier() == "prism.sidePanel.addressField" {
                foundAddressField = true
            }
            let className = NSStringFromClass(type(of: current))
            if className.contains("WKWebView") || className.contains("WebView") {
                foundWebView = true
            }
            stack.append(contentsOf: current.subviews)
        }
        #expect(foundSidebarVibrancy == true)
        #expect(foundWebView == false)
        #expect(foundAddressField == false)

        // Verify independent navigation histories (navigating @sidepanel never mutates main tab).
        _ = try sidePanel.navigate(to: "https://example.com/side-docs")
        #expect(sidePanel.currentUrl == "https://example.com/side-docs")
        #expect(sidePanel.state.canGoBack == true)
        #expect(mainTab.url == "https://www.youtube.com/watch?v=mainVideo")
        #expect(mainTab.canGoBack == false)

        #expect(sidePanel.goBack() == true)
        #expect(sidePanel.currentUrl == "https://www.youtube.com/watch?v=sidePanelVideo")
        #expect(mainTab.url == "https://www.youtube.com/watch?v=mainVideo")

        // Synchronous OnBeforeResourceLoad ad blocking on @sidepanel.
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

        #expect(controller.pinnedApps.isEmpty == true)
        #expect(controller.railView.renderedPinnedAppCount == 0)

        let customApp = controller.addCustomPinnedApp(
            title: "Swift Docs",
            url: "swift.org/documentation",
            symbolName: "swift"
        )
        #expect(customApp.url == "https://swift.org/documentation")
        #expect(controller.pinnedApps.count == 1)
        #expect(controller.railView.renderedPinnedAppCount == 1)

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

        // Verify immediate synchronous teardown deltas (no suspension across `await`).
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

    // MARK: - 8. Dealloc Cleanup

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

    // MARK: - 9. CEF Opacity & Zero NSVisualEffectView Ancestor Invariant

    @Test("Expanded Side Panel CEF host is opaque with zero NSVisualEffectView ancestors while 44px rail retains .sidebar vibrancy and hidden modes collapse to 0pt")
    func sidePanelCefHostIsOpaqueAndIsolatedFromVisualEffectViewAncestors() throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://example.com"
        )
        defer { windowController.performCleanupOnClose() }

        let sidePanel = windowController.sidePanelController
        _ = try sidePanel.open(
            url: "https://example.com/sidepanel-opaque",
            layoutMode: .expanded
        )

        let windowContent = try #require(windowController.window?.contentView)
        windowContent.layoutSubtreeIfNeeded()

        let hostView = try #require(sidePanel.hostView)
        let hostSlot = sidePanel.railView.webContentHostSlot
        let customSlot = sidePanel.railView.customPanelHostSlot

        #expect(hostView.isOpaque == true)
        #expect(hostView.allowsVibrancy == false)
        #expect(hostSlot.isOpaque == true)
        #expect(hostSlot.allowsVibrancy == false)
        #expect(customSlot.isOpaque == true)
        #expect(customSlot.allowsVibrancy == false)

        // Walk the full superview chain all the way to the window root: zero NSVisualEffectView allowed.
        var cursor = hostView.superview
        var traversedAncestors = 0
        while let current = cursor {
            #expect(
                (current is NSVisualEffectView) == false,
                "Side panel CEF host must not sit inside NSVisualEffectView (\(type(of: current)))"
            )
            traversedAncestors += 1
            cursor = current.superview
        }
        #expect(traversedAncestors >= 4)

        // SidePanelRailView must still retain its `.sidebar` `.behindWindow` NSVisualEffectView
        // scoped strictly to the 44px icon rail (never overlapping the web content host slot).
        let sidebarEffects = sidePanel.railView.subviews.compactMap { $0 as? NSVisualEffectView }
            .filter { $0.material == .sidebar && $0.blendingMode == .behindWindow }
        #expect(sidebarEffects.count == 1)

        let sidebarEffect = try #require(sidebarEffects.first)
        let slotFrameInRail = hostSlot.convert(hostSlot.bounds, to: sidePanel.railView)
        #expect(sidebarEffect.frame.width == SidePanelMetrics.railWidth)
        #expect(sidebarEffect.frame.intersects(slotFrameInRail) == false)

        // Verify hidden (.collapsedEdge) & disabled modes resolve strictly to 0pt with zero residual strip.
        #expect(sidePanel.setLayoutMode(.collapsedEdge) == true)
        windowContent.layoutSubtreeIfNeeded()
        #expect(sidePanel.railView.frame.width == 0)
        #expect(sidebarEffect.frame.width == 0)
        #expect(sidePanel.railView.isLeadingBorderVisible == false)

        sidePanel.close()
        windowContent.layoutSubtreeIfNeeded()
        #expect(sidePanel.railView.frame.width == SidePanelMetrics.disabledWidth)
        #expect(sidePanel.railView.isLeadingBorderVisible == false)
    }

    // MARK: - 10. Requirement #7 & #8: Rail Button Geometry, `>` Preserves Page, `X` Resets to Google

    @Test("Rail places + directly above > / < and X at the bottom; > collapses while preserving page, whereas X closes and reloads Google on next open")
    func railBottomButtonGeometryAndCollapseVsResetToGoogle() throws {
        _ = NSApplication.shared
        let baselineHosts = prism_cef_host_active_instance_count()

        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://example.com"
        )
        defer { windowController.performCleanupOnClose() }

        let sidePanel = windowController.sidePanelController
        _ = try sidePanel.open(
            url: "https://docs.swift.org/swift-book",
            layoutMode: .expanded
        )

        let windowContent = try #require(windowController.window?.contentView)
        windowContent.layoutSubtreeIfNeeded()

        // Verify SF Symbol identities and vertical geometry (AppKit y grows upward: bottom X < >/< < + < Ora AI).
        #expect(sidePanel.railView.isHeaderBarVisible == false)
        #expect(sidePanel.railView.oraAIButtonSymbolName == "sparkles")
        #expect(sidePanel.railView.addButtonSymbolName == "plus")
        #expect(sidePanel.railView.expandToggleSymbolName == "chevron.right")
        #expect(sidePanel.railView.closeButtonSymbolName == "xmark")

        let closeFrame = sidePanel.railView.closeButtonFrameInRail
        let expandFrame = sidePanel.railView.expandToggleButtonFrameInRail
        let addFrame = sidePanel.railView.addButtonFrameInRail
        let oraFrame = sidePanel.railView.oraAIButtonFrameInRail

        #expect(expandFrame.minY > closeFrame.maxY)
        #expect(addFrame.minY > expandFrame.maxY)
        #expect(oraFrame.minY > addFrame.maxY)

        // 1. Clicking `>` collapses content pane to 44px rail, keeps live CEF host & URL, flips icon to `<`.
        let originalHandle = try #require(sidePanel.cefHostHandle)
        sidePanel.railView.simulateExpandToggleClick()
        #expect(sidePanel.layoutMode == .railOnly)
        #expect(sidePanel.railView.currentWidthConstant == 44)
        #expect(sidePanel.railView.expandToggleSymbolName == "chevron.left")
        #expect(sidePanel.hasLiveWebContents == true)
        #expect(sidePanel.cefHostHandle == originalHandle)
        #expect(sidePanel.currentUrl == "https://docs.swift.org/swift-book")
        #expect(sidePanel.shouldResetToGoogleOnNextOpen == false)

        // Clicking `<` expands and restores the exact previous webpage and CEF host (NOT Google).
        sidePanel.railView.simulateExpandToggleClick()
        #expect(sidePanel.layoutMode == .expanded)
        #expect(sidePanel.railView.expandToggleSymbolName == "chevron.right")
        #expect(sidePanel.cefHostHandle == originalHandle)
        #expect(sidePanel.currentUrl == "https://docs.swift.org/swift-book")
        #expect(readRawHostURL(sidePanel.cefHostHandle) == "https://docs.swift.org/swift-book")

        // 2. Clicking bottom `X` destroys live CEF host, clears cached URL, collapses to 44px rail (`<`),
        //    and marks `shouldResetToGoogleOnNextOpen = true`.
        sidePanel.railView.simulateCloseButtonClick()
        #expect(sidePanel.layoutMode == .railOnly)
        #expect(sidePanel.railView.currentWidthConstant == 44)
        #expect(sidePanel.railView.expandToggleSymbolName == "chevron.left")
        #expect(sidePanel.hasLiveWebContents == false)
        #expect(sidePanel.cefHostHandle == nil)
        #expect(sidePanel.currentUrl == nil)
        #expect(sidePanel.shouldResetToGoogleOnNextOpen == true)
        // Main tab host remains alive; side panel host was physically destroyed.
        #expect(prism_cef_host_active_instance_count() == baselineHosts + 1)

        // Re-opening via `<` automatically loads `https://www.google.com/` and clears the reset flag.
        sidePanel.railView.simulateExpandToggleClick()
        #expect(sidePanel.layoutMode == .expanded)
        #expect(sidePanel.railView.expandToggleSymbolName == "chevron.right")
        #expect(sidePanel.hasLiveWebContents == true)
        #expect(sidePanel.currentUrl == "https://www.google.com/")
        #expect(readRawHostURL(sidePanel.cefHostHandle) == "https://www.google.com/")
        #expect(sidePanel.shouldResetToGoogleOnNextOpen == false)

        // 3. Clicking `X`, then closing completely via toolbar toggle (`0pt`), then reopening via toolbar
        //    MUST ALSO automatically load `https://www.google.com/`.
        _ = try sidePanel.navigate(to: "https://example.org/deep-link")
        #expect(sidePanel.currentUrl == "https://example.org/deep-link")

        sidePanel.railView.simulateCloseButtonClick()
        #expect(sidePanel.shouldResetToGoogleOnNextOpen == true)

        sidePanel.close()
        #expect(sidePanel.layoutMode == .disabled)
        #expect(sidePanel.railView.currentWidthConstant == 0)
        #expect(sidePanel.shouldResetToGoogleOnNextOpen == true)

        _ = try sidePanel.open(layoutMode: .expanded)
        #expect(sidePanel.currentUrl == "https://www.google.com/")
        #expect(readRawHostURL(sidePanel.cefHostHandle) == "https://www.google.com/")
        #expect(sidePanel.shouldResetToGoogleOnNextOpen == false)
    }

    // MARK: - 11. Requirement #7: `+` Pins Active Main Tab with Persistence, Switching & Right-Click Removal

    @Test("Clicking + adds the active main tab to the 44px rail, persists across restarts, switches on click, and removes custom entries via context menu")
    func plusButtonPinsActiveMainTabPersistsAndRemoves() throws {
        _ = NSApplication.shared
        let suiteName = "com.projectprism.tests.sidepanel.\(UUID().uuidString)"
        let testDefaults = try #require(UserDefaults(suiteName: suiteName))
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let coreService = PrismCoreService(dataDir: ":memory:")
        let controller = SidePanelController(
            coreService: coreService,
            isFeatureEnabled: true,
            initialLayoutMode: .disabled,
            notificationCenter: NotificationCenter(),
            pinnedAppsStore: testDefaults
        )
        defer { controller.teardown() }

        #expect(controller.pinnedApps.isEmpty == true)
        #expect(controller.railView.renderedPinnedAppCount == 0)

        var currentMainTab = SidePanelMainTabSnapshot(
            title: "GitHub Prism",
            url: "https://github.com/example/prism",
            faviconURL: "https://github.com/favicon.ico"
        )
        var callbackHitCount = 0
        controller.onAddActiveMainTabToPanel = { [weak controller] in
            callbackHitCount += 1
            _ = controller?.addPinnedAppFromMainTab(currentMainTab)
        }

        // Clicking `+` invokes callback and appends custom shortcut with favicon metadata.
        controller.railView.simulateAddActiveTabClick()
        #expect(callbackHitCount == 1)
        #expect(controller.pinnedApps.count == 1)
        #expect(controller.railView.renderedPinnedAppCount == 1)

        let addedApp = try #require(controller.pinnedApps.last)
        #expect(addedApp.title == "GitHub Prism")
        #expect(addedApp.url == "https://github.com/example/prism")
        #expect(addedApp.faviconURL == "https://github.com/favicon.ico")
        #expect(addedApp.isBuiltIn == false)

        // Clicking `+` again on the same URL deduplicates instead of creating duplicate rail icons.
        controller.railView.simulateAddActiveTabClick()
        #expect(controller.pinnedApps.count == 1)

        // Internal pages (`prism://settings`) are safely rejected from pinning.
        currentMainTab = SidePanelMainTabSnapshot(
            title: "設定",
            url: "prism://settings/appearance",
            faviconURL: nil
        )
        controller.railView.simulateAddActiveTabClick()
        #expect(controller.pinnedApps.count == 1)

        // Clicking the newly pinned app opens and navigates `@sidepanel` to that website.
        controller.railView.simulatePinnedAppClick(id: addedApp.id)
        #expect(controller.layoutMode == .expanded)
        #expect(controller.currentUrl == "https://github.com/example/prism")
        #expect(controller.state.activePinnedAppID == addedApp.id)

        // Context menu exists for custom pinned apps so users can remove them.
        #expect(controller.railView.contextMenuForPinnedApp(id: addedApp.id) != nil)

        // Reconstructing a fresh SidePanelController with the same UserDefaults restores custom apps.
        let reloadedController = SidePanelController(
            coreService: PrismCoreService(dataDir: ":memory:"),
            isFeatureEnabled: true,
            initialLayoutMode: .disabled,
            notificationCenter: NotificationCenter(),
            pinnedAppsStore: testDefaults
        )
        defer { reloadedController.teardown() }

        #expect(reloadedController.pinnedApps.count == 1)
        #expect(reloadedController.pinnedApps.contains(where: {
            $0.url == "https://github.com/example/prism" && $0.faviconURL == "https://github.com/favicon.ico"
        }) == true)

        // Right-click removing the custom pinned app updates both state and persistent store cleanly to empty.
        reloadedController.railView.simulateRemovePinnedApp(id: addedApp.id)
        #expect(reloadedController.pinnedApps.isEmpty == true)
        #expect(reloadedController.railView.renderedPinnedAppCount == 0)

        let persistedAfterRemove = SidePanelPinnedAppsPersistence.load(from: testDefaults)
        #expect(persistedAfterRemove?.isEmpty == true)
    }

    // MARK: - 12. Requirement #7: Ora AI Custom Native View Slot & Web Switching

    @Test("Ora AI rail button toggles native customPanelHostSlot without allocating CEF host, preserves state across > / <, and resets to Google on X")
    func oraAICustomNativeSlotSwitchingAndReset() throws {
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

        let mockOraView = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 600))
        var oraSelectionCount = 0
        controller.onSelectOraAI = {
            oraSelectionCount += 1
        }
        controller.setCustomPanelView(mockOraView)

        // Selecting Ora AI opens the expanded custom native slot without spawning an unnecessary CEF host.
        controller.railView.simulateOraAIButtonClick()
        #expect(oraSelectionCount == 1)
        #expect(controller.layoutMode == .expanded)
        #expect(controller.activeContentKind == .oraAI)
        #expect(controller.railView.isCustomPanelVisible == true)
        #expect(controller.railView.mountedCustomPanelView === mockOraView)
        #expect(controller.railView.webContentHostSlot.isHidden == true)
        #expect(controller.hasLiveWebContents == false)
        #expect(prism_cef_host_active_instance_count() == baselineHosts)

        // Clicking `>` collapses to 44px rail; clicking `<` re-expands back to Ora AI without allocating CEF.
        controller.railView.simulateExpandToggleClick()
        #expect(controller.layoutMode == .railOnly)
        #expect(controller.activeContentKind == .oraAI)

        controller.railView.simulateExpandToggleClick()
        #expect(controller.layoutMode == .expanded)
        #expect(controller.activeContentKind == .oraAI)
        #expect(controller.railView.isCustomPanelVisible == true)
        #expect(prism_cef_host_active_instance_count() == baselineHosts)

        // Pin a custom website via `+`, then select it to switch seamlessly to `.web` mode and mount CEF.
        let customPinned = try #require(
            controller.addPinnedAppFromMainTab(
                title: "ChatGPT",
                url: "https://chatgpt.com",
                faviconURL: nil
            )
        )
        controller.railView.simulatePinnedAppClick(id: customPinned.id)
        #expect(controller.activeContentKind == .web)
        #expect(controller.railView.isCustomPanelVisible == false)
        #expect(controller.railView.webContentHostSlot.isHidden == false)
        #expect(controller.hasLiveWebContents == true)
        #expect(controller.currentUrl == "https://chatgpt.com/")

        // Switching back to Ora AI preserves the live CEF host in the background while showing Ora AI.
        controller.railView.simulateOraAIButtonClick()
        #expect(controller.activeContentKind == .oraAI)
        #expect(controller.railView.isCustomPanelVisible == true)
        #expect(controller.hasLiveWebContents == true)

        // Clicking bottom `X` closes active content and marks reset-to-Google; reopening loads Google.
        controller.railView.simulateCloseButtonClick()
        #expect(controller.layoutMode == .railOnly)
        #expect(controller.activeContentKind == .web)
        #expect(controller.hasLiveWebContents == false)
        #expect(controller.shouldResetToGoogleOnNextOpen == true)

        controller.railView.simulateExpandToggleClick()
        #expect(controller.layoutMode == .expanded)
        #expect(controller.activeContentKind == .web)
        #expect(controller.currentUrl == "https://www.google.com/")
    }

    // MARK: - 13. FIX-02: Default Rail Starts Empty, Legacy 3-Button Migration Preserves Custom Pins & Empty Rail Opens Google

    @Test("Side panel rail starts with zero default shortcuts, migrates legacy 3 built-in buttons without deleting custom pins, and still loads Google on open/X-reset")
    func defaultRailEmptyLegacyMigrationAndGoogleReset() throws {
        _ = NSApplication.shared

        // 1. Fresh controller has zero default shortcuts and hides top separator until user pins a site.
        let freshController = SidePanelController(
            coreService: PrismCoreService(dataDir: ":memory:"),
            isFeatureEnabled: true,
            initialLayoutMode: .disabled,
            notificationCenter: NotificationCenter(),
            pinnedAppsStore: nil
        )
        defer { freshController.teardown() }

        #expect(SidePanelPinnedApp.defaultBuiltInApps.isEmpty == true)
        #expect(freshController.pinnedApps.isEmpty == true)
        #expect(freshController.railView.renderedPinnedAppCount == 0)

        // Opening with no pinned sites loads Google cleanly; closing via `X` and reopening also loads Google.
        _ = try freshController.open(layoutMode: .expanded)
        #expect(freshController.currentUrl == "https://www.google.com/")
        #expect(freshController.railView.isTopSeparatorVisible == false)

        _ = try freshController.navigate(to: "https://example.org/reading")
        #expect(freshController.currentUrl == "https://example.org/reading")

        freshController.railView.simulateCloseButtonClick()
        #expect(freshController.layoutMode == .railOnly)
        #expect(freshController.hasLiveWebContents == false)
        #expect(freshController.shouldResetToGoogleOnNextOpen == true)

        freshController.railView.simulateExpandToggleClick()
        #expect(freshController.layoutMode == .expanded)
        #expect(freshController.currentUrl == "https://www.google.com/")

        // 2. Legacy UserDefaults containing ONLY the 3 old built-ins migrates once to empty.
        let legacyOnlySuite = "com.projectprism.tests.sidepanel.legacy-only.\(UUID().uuidString)"
        let legacyOnlyDefaults = try #require(UserDefaults(suiteName: legacyOnlySuite))
        defer { legacyOnlyDefaults.removePersistentDomain(forName: legacyOnlySuite) }

        let legacyBuiltIns: [SidePanelPinnedApp] = [
            SidePanelPinnedApp(id: "builtin.chatgpt", title: "ChatGPT", url: "https://chatgpt.com", symbolName: "bubble.left.and.text.bubble.right", isBuiltIn: true),
            SidePanelPinnedApp(id: "builtin.claude", title: "Claude", url: "https://claude.ai", symbolName: "text.bubble", isBuiltIn: true),
            SidePanelPinnedApp(id: "builtin.notes", title: "Notes", url: "https://www.notion.so", symbolName: "note.text", isBuiltIn: true),
        ]
        legacyOnlyDefaults.set(try JSONEncoder().encode(legacyBuiltIns), forKey: SidePanelPinnedAppsPersistence.defaultStorageKey)

        let migratedEmptyController = SidePanelController(
            coreService: PrismCoreService(dataDir: ":memory:"),
            isFeatureEnabled: true,
            initialLayoutMode: .disabled,
            notificationCenter: NotificationCenter(),
            pinnedAppsStore: legacyOnlyDefaults
        )
        defer { migratedEmptyController.teardown() }

        #expect(migratedEmptyController.pinnedApps.isEmpty == true)
        #expect(migratedEmptyController.railView.renderedPinnedAppCount == 0)

        // 3. Legacy UserDefaults containing old built-ins PLUS a user custom pin removes only old built-ins
        //    and strictly preserves the user's custom pin across restarts.
        let mixedSuite = "com.projectprism.tests.sidepanel.legacy-mixed.\(UUID().uuidString)"
        let mixedDefaults = try #require(UserDefaults(suiteName: mixedSuite))
        defer { mixedDefaults.removePersistentDomain(forName: mixedSuite) }

        let userCustom = SidePanelPinnedApp.custom(
            id: "custom.user-docs",
            title: "My Docs",
            url: "https://docs.swift.org/swift-book",
            faviconURL: "https://docs.swift.org/favicon.ico"
        )
        let mixedPayload = legacyBuiltIns + [
            SidePanelPinnedApp(id: "builtin.perplexity", title: "Perplexity", url: "https://www.perplexity.ai", symbolName: "sparkles", isBuiltIn: true),
            userCustom,
        ]
        mixedDefaults.set(try JSONEncoder().encode(mixedPayload), forKey: SidePanelPinnedAppsPersistence.defaultStorageKey)

        let migratedMixedController = SidePanelController(
            coreService: PrismCoreService(dataDir: ":memory:"),
            isFeatureEnabled: true,
            initialLayoutMode: .disabled,
            notificationCenter: NotificationCenter(),
            pinnedAppsStore: mixedDefaults
        )
        defer { migratedMixedController.teardown() }

        #expect(migratedMixedController.pinnedApps.count == 1)
        #expect(migratedMixedController.pinnedApps.first?.id == "custom.user-docs")
        #expect(migratedMixedController.pinnedApps.first?.url == "https://docs.swift.org/swift-book")

        // Adding a user-pinned ChatGPT AFTER migration must be kept across restarts (never stripped).
        let userAddedChatGPT = try #require(
            migratedMixedController.addPinnedAppFromMainTab(
                title: "ChatGPT",
                url: "https://chatgpt.com",
                faviconURL: nil
            )
        )
        #expect(userAddedChatGPT.isBuiltIn == false)

        let restartedMixed = SidePanelController(
            coreService: PrismCoreService(dataDir: ":memory:"),
            isFeatureEnabled: true,
            initialLayoutMode: .disabled,
            notificationCenter: NotificationCenter(),
            pinnedAppsStore: mixedDefaults
        )
        defer { restartedMixed.teardown() }

        #expect(restartedMixed.pinnedApps.count == 2)
        #expect(restartedMixed.pinnedApps.contains(where: { $0.id == "custom.user-docs" }) == true)
        #expect(restartedMixed.pinnedApps.contains(where: { $0.id == userAddedChatGPT.id }) == true)
    }

    // MARK: - 14. Regression: Clicking '>' to Collapse from Expanded Keeps 44px Rail & Buttons Visible in Live Window

    @Test("Collapsing expanded Side Panel via '>' in a live visible NSWindow keeps the 44px rail docked on the right edge with all buttons visibly laid out")
    func collapsingExpandedSidePanelViaChevronKeepsRailButtonsVisibleInLiveWindow() throws {
        _ = NSApplication.shared

        let core = PrismCoreService(dataDir: ":memory:")
        let container = WebContentContainerView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        let controller = SidePanelController(
            coreService: core,
            isFeatureEnabled: true,
            initialLayoutMode: .disabled,
            notificationCenter: NotificationCenter(),
            pinnedAppsStore: nil
        )
        defer { controller.teardown() }

        // Place test window strictly offscreen so tests never flash UI onto the desktop.
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 1200, height: 800),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.contentView = container
        window.orderBack(nil)
        defer {
            window.orderOut(nil)
            window.close()
        }

        container.attachSidePanelSlot(controller)
        controller.onStateChanged = { [weak container] _ in
            container?.notifySidePanelLayoutDidChange()
        }

        // 1. Expand side panel (44 + 380 = 424pt) inside visible window (mounts in SidePanelOverlayWindow).
        _ = try controller.open(url: "https://example.org", layoutMode: .expanded, animated: false)
        #expect(controller.layoutMode == .expanded)
        #expect(controller.railView.currentWidthConstant == 424)
        #expect(controller.railView.isRailVisible == true)

        // 2. Click `>` to collapse back to 44px railOnly (exact user flow).
        controller.railView.simulateExpandToggleClick()
        #expect(controller.layoutMode == .railOnly)
        #expect(controller.railView.currentWidthConstant == 44)
        #expect(controller.railView.isHidden == false)
        #expect(controller.railView.isRailVisible == true)
        #expect(controller.railView.expandToggleSymbolName == "chevron.left")

        // Verify the rail view is visibly positioned on the right 44pt edge (NEVER stuck at x=0 behind CEF!)
        // and all 4 rail buttons have valid non-zero frames inside the 44pt rail bounds.
        let panelView = controller.railView
        let panelWindow = try #require(panelView.window)
        #expect(panelWindow.isVisible == true)

        let panelRectInWindow = panelView.convert(panelView.bounds, to: nil)
        let panelScreenRect = panelWindow.convertToScreen(panelRectInWindow)
        let containerScreenRect = window.convertToScreen(container.convert(container.bounds, to: nil))

        #expect(abs(panelScreenRect.width - 44.0) <= 1.0)
        #expect(abs(panelScreenRect.maxX - containerScreenRect.maxX) <= 1.0)
        #expect(panelScreenRect.height >= 700.0)

        for buttonFrame in [
            panelView.oraAIButtonFrameInRail,
            panelView.addButtonFrameInRail,
            panelView.expandToggleButtonFrameInRail,
            panelView.closeButtonFrameInRail,
        ] {
            #expect(buttonFrame.width >= 24.0)
            #expect(buttonFrame.height >= 24.0)
            #expect(buttonFrame.minX >= 0.0 && buttonFrame.maxX <= 44.5)
            #expect(buttonFrame.minY >= 0.0 && buttonFrame.maxY <= panelScreenRect.height + 1.0)
        }

        // 3. Clicking `<` re-expands smoothly to 424pt with all controls intact.
        controller.railView.simulateExpandToggleClick()
        #expect(controller.layoutMode == .expanded)
        #expect(controller.railView.currentWidthConstant == 424)
        let reExpandedWindow = try #require(panelView.window)
        let reExpandedScreenRect = reExpandedWindow.convertToScreen(panelView.convert(panelView.bounds, to: nil))
        #expect(abs(reExpandedScreenRect.width - 424.0) <= 1.0)
        #expect(abs(reExpandedScreenRect.maxX - containerScreenRect.maxX) <= 1.0)

        // 4. Bottom `X` closes webpage and keeps 44px rail visibly docked on right edge with all buttons intact.
        controller.railView.simulateCloseButtonClick()
        #expect(controller.layoutMode == .railOnly)
        #expect(panelView.isHidden == false)
        let afterCloseWindow = try #require(panelView.window)
        let afterCloseScreenRect = afterCloseWindow.convertToScreen(panelView.convert(panelView.bounds, to: nil))
        #expect(abs(afterCloseScreenRect.width - 44.0) <= 1.0)
        #expect(abs(afterCloseScreenRect.maxX - containerScreenRect.maxX) <= 1.0)

        // 5. Left-docked mode also keeps 44px rail docked on the left edge when collapsing from expanded.
        controller.setPosition(.left)
        container.setSidePanelPosition(.left)
        controller.railView.simulateExpandToggleClick()
        #expect(controller.layoutMode == .expanded)
        controller.railView.simulateExpandToggleClick()
        #expect(controller.layoutMode == .railOnly)
        let leftRailWindow = try #require(panelView.window)
        let leftRailScreenRect = leftRailWindow.convertToScreen(panelView.convert(panelView.bounds, to: nil))
        #expect(abs(leftRailScreenRect.width - 44.0) <= 1.0)
        #expect(abs(leftRailScreenRect.minX - containerScreenRect.minX) <= 1.0)

        // 6. Closing completely hides the overlay window and leaves 0pt residual width.
        controller.close(animated: false)
        #expect(controller.layoutMode == .disabled)
        #expect(controller.railView.currentWidthConstant == 0)
        #expect(panelView.isHidden == true)
    }
}
