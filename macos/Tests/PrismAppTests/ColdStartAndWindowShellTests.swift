import AppKit
import CefBridge
import Foundation
import PrismAppCore
import PrismCoreService
import Testing

@Suite("Cold Start, Native AppKit Shell & Input Tests")
@MainActor
struct ColdStartAndWindowShellTests {
    @Test("Cold start initialization completes under 800ms PRD threshold")
    func coldStartUnder800ms() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-coldstart-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let startNanos = DispatchTime.now().uptimeNanoseconds

        let coreService = PrismCoreService(dataDir: tempDir.path)
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://example.com"
        )
        defer { windowController.performCleanupOnClose() }

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000_000.0
        print("[PrismAppTests] Cold start (PrismCoreService + BrowserWindowController + first tab): \(String(format: "%.2f", elapsedMs)) ms")

        #expect(windowController.tabManager.tabCount == 1)
        #expect(windowController.tabManager.activeTab?.hostView != nil)
        #expect(elapsedMs < 800.0, "Cold start took \(elapsedMs)ms, exceeding the 800ms PRD limit")
    }

    @Test("BrowserWindowController uses pure native AppKit Unified Titlebar and NSVisualEffectView with zero WebView")
    func nativeUnifiedTitlebarAndVisualEffectView() throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://example.com"
        )
        defer { windowController.performCleanupOnClose() }

        let window = try #require(windowController.window)
        #expect(window.styleMask.contains(.titled))
        #expect(window.styleMask.contains(.closable))
        #expect(window.styleMask.contains(.miniaturizable))
        #expect(window.styleMask.contains(.resizable))
        #expect(window.styleMask.contains(.fullSizeContentView))
        #expect(window.titlebarAppearsTransparent == true)
        #expect(window.titleVisibility == .hidden)
        #expect(window.toolbarStyle == .unified)

        // Traverse entire AppKit view hierarchy to confirm NSVisualEffectView (.behindWindow)
        // and guarantee zero WKWebView usage.
        let contentView = try #require(window.contentView)
        var visualEffectViews: [NSVisualEffectView] = []
        var foundWebView = false
        var stack: [NSView] = [contentView]
        while let current = stack.popLast() {
            if let vev = current as? NSVisualEffectView {
                visualEffectViews.append(vev)
            }
            let className = NSStringFromClass(type(of: current))
            if className.contains("WKWebView") || className.contains("WebView") {
                foundWebView = true
            }
            stack.append(contentsOf: current.subviews)
        }

        #expect(!visualEffectViews.isEmpty)
        #expect(visualEffectViews.contains { $0.blendingMode == .behindWindow && $0.material == .titlebar })
        #expect(visualEffectViews.contains { $0.blendingMode == .behindWindow && $0.material == .sidebar })
        #expect(foundWebView == false)
    }

    @Test("Smart address bar resolver handles URLs, loopback, search queries, and rejects dangerous schemes")
    func smartAddressBarResolution() {
        #expect(AddressBarInputResolver.resolve("example.com") == "https://example.com")
        #expect(AddressBarInputResolver.resolve("news.ycombinator.com/newest") == "https://news.ycombinator.com/newest")
        #expect(AddressBarInputResolver.resolve("localhost:3000/api") == "http://localhost:3000/api")
        #expect(AddressBarInputResolver.resolve("127.0.0.1:8080") == "http://127.0.0.1:8080")
        #expect(AddressBarInputResolver.resolve("https://swift.org") == "https://swift.org")
        #expect(AddressBarInputResolver.resolve("about:blank") == "about:blank")

        let searchResult = AddressBarInputResolver.resolve("swift 6 appkit promotion")
        #expect(searchResult.hasPrefix("https://www.google.com/search?q="))

        let ddgResult = AddressBarInputResolver.resolve("swift 6 appkit promotion", searchEngine: .duckDuckGo)
        #expect(ddgResult.hasPrefix("https://duckduckgo.com/?q="))

        let bingResult = AddressBarInputResolver.resolve("swift 6 appkit promotion", searchEngine: .bing)
        #expect(bingResult.hasPrefix("https://www.bing.com/search?q="))

        let jsSchemeResult = AddressBarInputResolver.resolve("javascript:alert(1)")
        #expect(jsSchemeResult.hasPrefix("https://www.google.com/search?q="))
        let fileSchemeResult = AddressBarInputResolver.resolve("file:///etc/passwd")
        #expect(fileSchemeResult.hasPrefix("https://www.google.com/search?q="))
        let dataSchemeResult = AddressBarInputResolver.resolve("data:text/html,<script>alert(1)</script>")
        #expect(dataSchemeResult.hasPrefix("https://www.google.com/search?q="))

        #expect(AddressBarInputResolver.origin(for: "https://News.Example.COM:443/article?id=1") == "https://news.example.com")
        #expect(AddressBarInputResolver.origin(for: "http://localhost:11434/api/tags") == "http://localhost:11434")
    }

    @Test("Standard macOS menu shortcuts, trackpad swipe navigation, and Esc hardware takeover work end-to-end")
    func menuShortcutsSwipeAndEscTakeover() throws {
        _ = NSApplication.shared
        let menu = BrowserMenuBuilder.makeMainMenu()

        func findMenuItem(key: String, action: Selector) -> NSMenuItem? {
            for top in menu.items {
                if let submenu = top.submenu {
                    for item in submenu.items where item.keyEquivalent == key && item.action == action {
                        return item
                    }
                }
            }
            return nil
        }

        #expect(findMenuItem(key: "n", action: #selector(BrowserMenuActions.prismNewWindow(_:))) != nil)
        #expect(findMenuItem(key: "t", action: #selector(BrowserMenuActions.prismNewTab(_:))) != nil)
        #expect(findMenuItem(key: "w", action: #selector(BrowserMenuActions.prismCloseTab(_:))) != nil)
        #expect(findMenuItem(key: "l", action: #selector(BrowserMenuActions.prismFocusAddressBar(_:))) != nil)
        #expect(findMenuItem(key: "r", action: #selector(BrowserMenuActions.prismReloadPage(_:))) != nil)
        #expect(findMenuItem(key: "[", action: #selector(BrowserMenuActions.prismGoBack(_:))) != nil)
        #expect(findMenuItem(key: "]", action: #selector(BrowserMenuActions.prismGoForward(_:))) != nil)
        #expect(findMenuItem(key: ",", action: #selector(BrowserMenuActions.prismOpenSettings(_:))) != nil)
        #expect(findMenuItem(key: "\u{1b}", action: #selector(BrowserMenuActions.prismEmergencyCancelAgent(_:))) != nil)
        for num in 1...9 {
            let item = findMenuItem(key: "\(num)", action: #selector(BrowserMenuActions.prismSelectTabByShortcut(_:)))
            #expect(item?.tag == num)
        }

        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://example.com/page1"
        )
        defer { windowController.performCleanupOnClose() }

        #expect(windowController.tabManager.navigateActiveTab(to: "https://example.com/page2") == true)
        #expect(windowController.tabManager.activeTab?.canGoBack == true)

        // Trackpad two-finger swipe right -> Go Back
        windowController.webContentContainer.handleSwipe(deltaX: 1.0)
        #expect(windowController.tabManager.activeTab?.url == "https://example.com/page1")
        #expect(windowController.tabManager.activeTab?.canGoForward == true)

        // Trackpad two-finger swipe left -> Go Forward
        windowController.webContentContainer.handleSwipe(deltaX: -1.0)
        #expect(windowController.tabManager.activeTab?.url == "https://example.com/page2")

        // Hardware Esc emergency cancel must complete well below 100ms.
        let escStart = DispatchTime.now().uptimeNanoseconds
        windowController.prismEmergencyCancelAgent(nil)
        windowController.webContentContainer.cancelOperation(nil)
        let escMs = Double(DispatchTime.now().uptimeNanoseconds - escStart) / 1_000_000.0
        #expect(escMs < 100.0)
    }

    @Test("TabItem navigate and reload each dispatch OnLoadEnd exactly once without premature fabrication")
    func navigateAndReloadDispatchSingleOnLoadEnd() throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://example.com/start"
        )
        defer { windowController.performCleanupOnClose() }

        let tab = try #require(windowController.tabManager.activeTab)
        let initialLoadEnds = tab.loadEndCount

        // Single navigation must fire OnLoadEnd exactly once and clear isLoading.
        #expect(tab.navigate(to: "https://example.com/next", coreService: coreService) == true)
        #expect(tab.isLoading == false)
        #expect(tab.loadEndCount == initialLoadEnds + 1)

        // Single reload must fire OnLoadEnd exactly once and clear isLoading.
        #expect(tab.reload(coreService: coreService) == true)
        #expect(tab.isLoading == false)
        #expect(tab.loadEndCount == initialLoadEnds + 2)

        // A blocked main-frame navigation must clear isLoading and NOT fire OnLoadEnd.
        let blockedNav = tab.navigate(
            to: "https://googleads.g.doubleclick.net/pagead/ads?client=ca-pub-123",
            coreService: coreService
        )
        #expect(blockedNav == false)
        #expect(tab.isLoading == false)
        #expect(tab.loadEndCount == initialLoadEnds + 2)
    }

    @Test("Web content container and CEF host are opaque, disable vibrancy, and sit outside/non-overlapping with all top-chrome NSVisualEffectViews")
    func webContentAreaIsOpaqueAndIsolatedFromVisualEffectViews() throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://www.google.com/?hl=zh_TW"
        )
        defer { windowController.performCleanupOnClose() }

        let window = try #require(windowController.window)
        let contentView = try #require(window.contentView)
        let webContainer = windowController.webContentContainer
        let activeTab = try #require(windowController.tabManager.activeTab)
        let hostView = try #require(activeTab.hostView)

        #expect(window.isOpaque == true)
        #expect(webContainer.isOpaque == true)
        #expect(webContainer.allowsVibrancy == false)
        #expect(hostView.isOpaque == true)
        #expect(hostView.allowsVibrancy == false)

        func hasVisualEffectAncestor(_ view: NSView) -> Bool {
            var cursor = view.superview
            while let current = cursor {
                if current is NSVisualEffectView {
                    return true
                }
                cursor = current.superview
            }
            return false
        }

        func isInsideSidePanel(_ view: NSView) -> Bool {
            var cursor: NSView? = view
            while let current = cursor {
                if current is SidePanelRailView {
                    return true
                }
                cursor = current.superview
            }
            return false
        }

        #expect(hasVisualEffectAncestor(webContainer) == false)
        #expect(hasVisualEffectAncestor(hostView) == false)

        func assertNoTopChromeVisualEffectOverlap() {
            contentView.layoutSubtreeIfNeeded()
            let webFrameInContent = webContainer.frame
            #expect(webFrameInContent.width > 0)
            #expect(webFrameInContent.height > 0)

            var topChromeBehindWindowVisualEffects: [NSVisualEffectView] = []
            var stack: [NSView] = [contentView]
            while let current = stack.popLast() {
                if let vev = current as? NSVisualEffectView,
                   vev.blendingMode == .behindWindow,
                   !isInsideSidePanel(vev)
                {
                    topChromeBehindWindowVisualEffects.append(vev)
                }
                stack.append(contentsOf: current.subviews)
            }

            // Must cover `rootVisualEffect`, `TabStripView.backgroundEffect`, and `UnifiedToolbarView.backgroundEffect`.
            #expect(topChromeBehindWindowVisualEffects.count >= 3)
            for vev in topChromeBehindWindowVisualEffects {
                let vevFrameInContent = vev.convert(vev.bounds, to: contentView)
                #expect(
                    vevFrameInContent.intersects(webFrameInContent) == false,
                    "Behind-window NSVisualEffectView frame \(vevFrameInContent) must not overlap webContentContainer frame \(webFrameInContent)"
                )
            }
        }

        // Verify both with Bookmarks Bar collapsed and expanded.
        assertNoTopChromeVisualEffectOverlap()
        windowController.prismToggleBookmarksBar(nil)
        assertNoTopChromeVisualEffectOverlap()
    }

    @Test("PRISM_CEF_CACHE_DIR overrides default CEF cache directory only for non-empty absolute paths")
    func cefCacheDirectoryEnvironmentOverride() {
        let defaultURL = PrismAppDelegate.defaultCefCacheDirectoryURL(environment: [:])
        #expect(defaultURL.path.hasSuffix("/com.projectprism.browser.macos/cef-cache"))

        let overrideURL = PrismAppDelegate.defaultCefCacheDirectoryURL(
            environment: ["PRISM_CEF_CACHE_DIR": "  /tmp/prism-verify/../prism-isolated-cef-cache  "]
        )
        #expect(overrideURL.path == "/tmp/prism-isolated-cef-cache")
        #expect(overrideURL.hasDirectoryPath == true)

        for invalidOverride in ["", "   \n\t ", "relative/cef-cache", "./cef-cache"] {
            let fallbackURL = PrismAppDelegate.defaultCefCacheDirectoryURL(
                environment: ["PRISM_CEF_CACHE_DIR": invalidOverride]
            )
            #expect(fallbackURL == defaultURL)
        }
    }

    @Test("PrismAppDelegate exits early without opening a duplicate shell window when CEF notifies an existing instance")
    func appDelegateEarlyExitOnAlreadyRunningRelaunchNotification() {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let tempCache = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-relaunch-early-exit-\(UUID().uuidString)", isDirectory: true)
        var capturedCachePath: String?
        var earlyExitCount = 0

        let delegate = PrismAppDelegate(
            coreService: coreService,
            autoInitializeCefRuntime: true,
            cefCacheDirectoryURL: tempCache,
            earlyExitHandler: {
                earlyExitCount += 1
            },
            cefInitializer: { path in
                capturedCachePath = path
                return (initialized: false, relaunchNotified: true)
            }
        )
        defer { delegate.windowManager.closeAllWindows() }

        delegate.applicationDidFinishLaunching(
            Notification(name: NSApplication.didFinishLaunchingNotification)
        )

        #expect(capturedCachePath == tempCache.path)
        #expect(delegate.didInitializeCefRuntime == false)
        #expect(delegate.didExitEarlyForExistingInstance == true)
        #expect(earlyExitCount == 1)
        #expect(delegate.windowManager.windowControllers.isEmpty == true)
    }

    @Test("handleAlreadyRunningAppRelaunch reuses existing native window, opens safe URL tabs, and rejects dangerous schemes")
    func alreadyRunningAppRelaunchReusesNativeWindowAndRejectsDangerousSchemes() throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let delegate = PrismAppDelegate(
            coreService: coreService,
            autoInitializeCefRuntime: false
        )
        defer { delegate.windowManager.closeAllWindows() }

        // 1. Existing native window is reused and receives a new tab for valid https URLs.
        let existingWindow = delegate.windowManager.openNewWindow(
            initialURL: "https://example.com",
            show: false
        )
        #expect(delegate.windowManager.windowCount == 1)
        #expect(existingWindow.tabManager.tabCount == 1)

        delegate.handleAlreadyRunningAppRelaunch(requestedURL: "https://swift.org/documentation")
        #expect(delegate.windowManager.windowCount == 1)
        #expect(existingWindow.tabManager.tabCount == 2)
        #expect(existingWindow.tabManager.activeTab?.url == "https://swift.org/documentation")

        // 2. Empty or nil URL activates existing window without spawning extra windows or tabs.
        delegate.handleAlreadyRunningAppRelaunch(requestedURL: nil)
        delegate.handleAlreadyRunningAppRelaunch(requestedURL: "   \n ")
        #expect(delegate.windowManager.windowCount == 1)
        #expect(existingWindow.tabManager.tabCount == 2)

        // 3. Dangerous schemes must be rejected without creating tabs or navigating.
        for dangerousURL in [
            "javascript:alert(1)",
            "JAVASCRIPT:void(0)",
            "file:///etc/passwd",
            "data:text/html,<script>alert(1)</script>",
            "vbscript:msgbox(1)",
        ] {
            delegate.handleAlreadyRunningAppRelaunch(requestedURL: dangerousURL)
            #expect(delegate.windowManager.windowCount == 1)
            #expect(existingWindow.tabManager.tabCount == 2)
            #expect(existingWindow.tabManager.activeTab?.url == "https://swift.org/documentation")
        }

        // 4. When no windows remain open, relaunch opens a native window with safe URL (or default home on dangerous scheme).
        delegate.windowManager.closeAllWindows()
        #expect(delegate.windowManager.windowControllers.isEmpty)

        delegate.handleAlreadyRunningAppRelaunch(requestedURL: "javascript:alert(1)")
        #expect(delegate.windowManager.windowCount == 1)
        let reopened = try #require(delegate.windowManager.windowControllers.first)
        #expect(reopened.tabManager.activeTab?.url == AddressBarInputResolver.defaultHomeURL)
    }
}
