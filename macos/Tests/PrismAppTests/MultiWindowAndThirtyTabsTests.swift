import AppKit
import CefBridge
import Foundation
import PrismAppCore
import PrismCoreService
import Testing

@Suite("30+ Tabs Lifecycle, Real Ad Blocking & Multi-Window Isolation Tests")
@MainActor
struct MultiWindowAndThirtyTabsTests {
    @Test("30 concurrent tabs create, switch, accumulate real CefBridge ad blocks, and close with zero host leaks")
    func thirtyTabsLifecycleAndRealAdBlocking() throws {
        _ = NSApplication.shared
        let baselineHosts = prism_cef_host_active_instance_count()

        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowManager = WindowManager(coreService: coreService)
        let controller = windowManager.openNewWindow(
            initialURL: "https://site0.example.com/home",
            show: false
        )

        let createStart = DispatchTime.now().uptimeNanoseconds
        for idx in 1..<30 {
            let domain = idx % 3 == 0 ? "https://www.youtube.com/watch?v=vid\(idx)" : "https://site\(idx).example.com/article"
            controller.tabManager.createTab(url: domain, select: false)
        }
        let createMs = Double(DispatchTime.now().uptimeNanoseconds - createStart) / 1_000_000.0
        print("[PrismAppTests] Created 30 live tabs with isolated CefBridge NSViews in \(String(format: "%.2f", createMs)) ms")

        #expect(controller.tabManager.tabCount == 30)
        #expect(controller.tabStripView.renderedTabCount == 30)
        #expect(controller.webContentContainer.hostedTabCount == 30)
        #expect(prism_cef_host_active_instance_count() == baselineHosts + 30)

        // Verify all 30 CefBridge handles and NSViews are distinct objects.
        let distinctHostViews = Set(controller.tabManager.tabs.compactMap { $0.hostView.map(ObjectIdentifier.init) })
        #expect(distinctHostViews.count == 30)

        // Verify Cmd+1..9 tab switching (including Cmd+9 jumping to tab #30).
        let lastTab = try #require(controller.tabManager.selectTab(shortcutNumber: 9))
        #expect(lastTab.id == controller.tabManager.tabs[29].id)
        #expect(controller.toolbarView.addressText == lastTab.url)

        let fourthTab = try #require(controller.tabManager.selectTab(shortcutNumber: 4))
        #expect(fourthTab.id == controller.tabManager.tabs[3].id)
        #expect(controller.toolbarView.addressText == fourthTab.url)

        // Fire real subresource requests through CefBridge -> OnBeforeResourceLoad -> PrismCoreService -> Rust adblock-rust
        // across multiple tabs and confirm per-tab, per-site, and toolbar badge counters update accurately.
        let activeTab = try #require(controller.tabManager.activeTab)
        let ytAd1 = activeTab.evaluateSubresourceRequest(
            requestURL: "https://googleads.g.doubleclick.net/pagead/ads?client=ca-pub-999",
            resourceType: "script"
        )
        let ytAd2 = activeTab.evaluateSubresourceRequest(
            requestURL: "https://www.youtube.com/api/stats/ads?adformat=15_2_1",
            resourceType: "xhr"
        )
        let ytLiveHeartbeat = activeTab.evaluateSubresourceRequest(
            requestURL: "https://www.youtube.com/youtubei/v1/player/heartbeat?live=1",
            resourceType: "xhr"
        )

        #expect(ytAd1.block == true)
        #expect(ytAd2.block == true)
        #expect(ytLiveHeartbeat.block == false)
        #expect(activeTab.blockedCount == 2)
        #expect(controller.toolbarView.displayedShieldBlockedCount == 2)
        #expect(controller.tabManager.blockedCountForSite(origin: activeTab.currentOrigin) == 2)

        // Fire ad requests on another non-active tab and verify isolation (active toolbar count stays 2).
        let tab15 = controller.tabManager.tabs[14]
        let dcAd = tab15.evaluateSubresourceRequest(
            requestURL: "https://pagead2.googlesyndication.com/pagead/js/adsbygoogle.js",
            resourceType: "script"
        )
        #expect(dcAd.block == true)
        #expect(tab15.blockedCount == 1)
        #expect(controller.toolbarView.displayedShieldBlockedCount == 2)

        // Switch to tab15 and confirm toolbar badge immediately reflects tab15's count (1).
        _ = controller.tabManager.selectTab(id: tab15.id)
        #expect(controller.toolbarView.displayedShieldBlockedCount == 1)

        // Sequentially close all 30 tabs; closing the last tab must close the window and release all hosts.
        for _ in 0..<29 {
            #expect(controller.tabManager.closeActiveTab() == true)
        }
        #expect(controller.tabManager.tabCount == 1)
        #expect(windowManager.windowCount == 1)

        // Closing the final tab closes the owning window cleanly.
        #expect(controller.tabManager.closeActiveTab() == true)
        #expect(controller.tabManager.tabCount == 0)
        #expect(windowManager.windowCount == 0)
        #expect(prism_cef_host_active_instance_count() == baselineHosts)
    }

    @Test("Multiple windows maintain strictly isolated TabManagers, navigation histories, and CefBridge containers")
    func multiWindowIsolation() throws {
        _ = NSApplication.shared
        let baselineHosts = prism_cef_host_active_instance_count()

        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowManager = WindowManager(coreService: coreService)

        let windowA = windowManager.openNewWindow(initialURL: "https://alpha.example.com/1", show: false)
        let windowB = windowManager.openNewWindow(initialURL: "https://beta.example.com/start", show: false)
        defer { windowManager.closeAllWindows() }

        #expect(windowManager.windowCount == 2)
        #expect(windowA.windowID != windowB.windowID)
        #expect(windowA.tabManager !== windowB.tabManager)

        // Mutate window A: navigate forward, add a tab, block an ad.
        #expect(windowA.tabManager.navigateActiveTab(to: "https://alpha.example.com/2") == true)
        windowA.tabManager.createTab(url: "https://alpha.example.com/extra", select: true)
        let blockedInA = try #require(windowA.tabManager.activeTab).evaluateSubresourceRequest(
            requestURL: "https://googleads.g.doubleclick.net/pagead/ads?slot=alpha",
            resourceType: "script"
        )
        #expect(blockedInA.block == true)

        // Window B must remain completely untouched.
        #expect(windowB.tabManager.tabCount == 1)
        #expect(windowB.tabManager.activeTab?.url == "https://beta.example.com/start")
        #expect(windowB.tabManager.activeTab?.canGoBack == false)
        #expect(windowB.tabManager.activeTab?.blockedCount == 0)
        #expect(windowB.toolbarView.displayedShieldBlockedCount == 0)

        // Closing window A must tear down A's 2 tabs without disturbing window B's live host.
        windowA.performCleanupOnClose()
        #expect(windowManager.windowCount == 1)
        #expect(prism_cef_host_active_instance_count() == baselineHosts + 1)
        #expect(windowB.tabManager.navigateActiveTab(to: "https://beta.example.com/next") == true)
        #expect(windowB.tabManager.activeTab?.url == "https://beta.example.com/next")
        #expect(windowB.tabManager.activeTab?.canGoBack == true)

        windowManager.closeAllWindows()
        #expect(windowManager.windowCount == 0)
        #expect(prism_cef_host_active_instance_count() == baselineHosts)
    }
}
