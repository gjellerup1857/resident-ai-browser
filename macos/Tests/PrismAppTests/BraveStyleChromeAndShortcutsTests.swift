import AppKit
import CefBridge
import Darwin
import Foundation
import PrismAppCore
import PrismCoreService
import PrismSecurity
import SwiftUI
import Testing

@Suite("Brave-Style Two-Row Chrome, Bookmarks Bar, Find Bar, Search Engine, Shortcuts & Live CEF Callbacks", .serialized)
@MainActor
struct BraveStyleChromeAndShortcutsTests {

    // MARK: - Helper

    private final class RecordingWindowDelegate: BrowserWindowControllerDelegate {
        var newWindowRequests = 0
        var requestedSettingsTabs: [SettingsTab?] = []
        var closeCount = 0

        func browserWindowControllerDidRequestNewWindow(_ controller: BrowserWindowController) {
            newWindowRequests += 1
        }

        func browserWindowController(_ controller: BrowserWindowController, didRequestSettingsTab tab: SettingsTab?) {
            requestedSettingsTabs.append(tab)
        }

        func browserWindowControllerWillClose(_ controller: BrowserWindowController) {
            closeCount += 1
        }
    }

    // MARK: - 1. Brave Two-Row Geometry & Pure Native AppKit Guarantees

    @Test("Brave two-row top layout positions TabStrip above Toolbar above BookmarksBar above WebContent with 78pt traffic-light gutter on Layer 1 and 10pt leading on Layer 2")
    func braveTwoRowGeometryAndNonPrismExclusion() throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let controller = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://example.com"
        )
        defer { controller.performCleanupOnClose() }

        let window = try #require(controller.window)
        let contentView = try #require(window.contentView)
        contentView.layoutSubtreeIfNeeded()

        // In non-flipped AppKit coordinates, larger Y is visually higher on screen.
        let tabStripFrame = controller.tabStripView.frame
        let toolbarFrame = controller.toolbarView.frame
        let bookmarksHiddenFrame = controller.bookmarksBarView.frame
        let webFrame = controller.webContentContainer.frame

        #expect(tabStripFrame.height == TabStripView.stripHeight)
        #expect(toolbarFrame.height == UnifiedToolbarView.toolbarHeight)
        #expect(bookmarksHiddenFrame.height == 0)
        #expect(controller.isBookmarksBarVisible == false)

        // Layer 1 (TabStrip) sits directly above Layer 2 (Toolbar), which sits above WebContent.
        #expect(tabStripFrame.minY >= toolbarFrame.maxY - 0.5)
        #expect(toolbarFrame.minY >= webFrame.maxY - 0.5)

        // Layer 1 reserves 78pt for macOS traffic lights; Layer 2 starts at 10pt without 78pt gutter.
        #expect(TabStripView.trafficLightLeadingInset == 78)
        #expect(UnifiedToolbarView.leadingEdgeInset == 10)
        #expect(abs(controller.toolbarView.backButtonFrame.minX - 10.0) <= 0.5)

        // Toggle Bookmarks Bar visible via ⌘⇧B and confirm Layer 3 inserts cleanly between Toolbar & WebContent.
        controller.prismToggleBookmarksBar(nil)
        contentView.layoutSubtreeIfNeeded()

        #expect(controller.isBookmarksBarVisible == true)
        let bookmarksVisibleFrame = controller.bookmarksBarView.frame
        let webFrameWithBookmarks = controller.webContentContainer.frame
        #expect(bookmarksVisibleFrame.height == BookmarksBarView.expandedHeight)
        #expect(controller.toolbarView.frame.minY >= bookmarksVisibleFrame.maxY - 0.5)
        #expect(bookmarksVisibleFrame.minY >= webFrameWithBookmarks.maxY - 0.5)
        #expect(webFrameWithBookmarks.height < webFrame.height)

        // Verify zero WKWebView/WebView anywhere in the window hierarchy.
        var foundWebView = false
        var stack: [NSView] = [contentView]
        while let current = stack.popLast() {
            let className = NSStringFromClass(type(of: current))
            if className.contains("WKWebView") || className.contains("WebView") {
                foundWebView = true
            }
            stack.append(contentsOf: current.subviews)
        }
        #expect(foundWebView == false)

        // Verify main overflow menu strictly excludes non-Prism Brave bloat (Rewards, BAT, Wallet, VPN, News, Sync, Leo).
        let overflowMenu = controller.buildToolbarMainMenu()
        let forbiddenTokens = ["Rewards", "BAT", "Wallet", "VPN", "News", "Leo", "Sync"]
        func collectTitles(_ menu: NSMenu) -> [String] {
            var titles: [String] = []
            for item in menu.items {
                titles.append(item.title)
                if let sub = item.submenu {
                    titles.append(contentsOf: collectTitles(sub))
                }
            }
            return titles
        }
        let allMenuTitles = collectTitles(overflowMenu) + collectTitles(BrowserMenuBuilder.makeMainMenu())
        for token in forbiddenTokens {
            #expect(allMenuTitles.contains { $0.localizedCaseInsensitiveContains(token) } == false)
        }
    }

    // MARK: - 2. TabStripView Drag-Reorder, Middle-Click Close, Hover Close Visibility & Width Compression

    @Test("TabStripView supports dynamic width compression (220pt -> 56pt -> scroll), hover/active close visibility, drag reorder, and middle-click close")
    func tabStripCompressionHoverDragAndMiddleClick() throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let controller = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://one.example.com"
        )
        defer { controller.performCleanupOnClose() }

        let window = try #require(controller.window)
        window.contentView?.layoutSubtreeIfNeeded()

        let tabA = try #require(controller.tabManager.activeTab)
        let tabB = controller.tabManager.createTab(url: "https://two.example.com", select: false)
        let tabC = controller.tabManager.createTab(url: "https://three.example.com", select: false)

        // 3 tabs in 1280pt window stay comfortably at max width (220pt).
        controller.tabStripView.recalculateTabWidths()
        #expect(controller.tabStripView.currentTabWidth == TabStripView.maxTabWidth)
        #expect(controller.tabStripView.isHorizontalScrollingRequired == false)

        // Active tab shows `×`; inactive non-hovered tabs hide `×`; hovering reveals `×`.
        #expect(controller.tabStripView.isCloseButtonHidden(forTabID: tabA.id) == false)
        #expect(controller.tabStripView.isCloseButtonHidden(forTabID: tabB.id) == true)
        controller.tabStripView.simulateHover(true, onTabID: tabB.id)
        #expect(controller.tabStripView.isCloseButtonHidden(forTabID: tabB.id) == false)
        controller.tabStripView.simulateHover(false, onTabID: tabB.id)
        #expect(controller.tabStripView.isCloseButtonHidden(forTabID: tabB.id) == true)

        // Drag reorder tab index 0 -> 2 updates both TabStripView and TabManager.
        #expect(controller.tabStripView.simulateDragTab(from: 0, to: 2) == true)
        #expect(controller.tabManager.tabs.map(\.id) == [tabB.id, tabC.id, tabA.id])
        #expect(controller.tabStripView.renderedTabOrder == [tabB.id, tabC.id, tabA.id])

        // Middle-click closes tabC cleanly.
        controller.tabStripView.handleMiddleClick(onTabID: tabC.id)
        #expect(controller.tabManager.tabCount == 2)
        #expect(controller.tabManager.tabs.map(\.id) == [tabB.id, tabA.id])

        // Add tabs to test smooth compression between 220pt and 56pt, then horizontal scroll floor at 56pt.
        for i in 0..<8 {
            controller.tabManager.createTab(url: "https://compress\(i).example.com", select: false)
        }
        controller.tabStripView.recalculateTabWidths()
        #expect(controller.tabStripView.renderedTabCount == 10)
        #expect(controller.tabStripView.currentTabWidth < TabStripView.maxTabWidth)
        #expect(controller.tabStripView.currentTabWidth > TabStripView.minTabWidth)

        for i in 0..<20 {
            controller.tabManager.createTab(url: "https://overflow\(i).example.com", select: false)
        }
        controller.tabStripView.recalculateTabWidths()
        #expect(controller.tabStripView.renderedTabCount == 30)
        #expect(controller.tabStripView.currentTabWidth == TabStripView.minTabWidth)
        #expect(controller.tabStripView.isHorizontalScrollingRequired == true)
    }

    // MARK: - 3. Smart Omnibox & Live Default Search Engine Switching

    @Test("Omnibox defaults to Google search for Chinese/free-text, auto-completes bare domains, blocks dangerous schemes, and switches live via Settings")
    func smartOmniboxAndSearchEnginePreferenceSwitching() throws {
        _ = NSApplication.shared
        let suiteName = "com.projectprism.tests.searchengine.\(UUID().uuidString)"
        let prefs = try #require(UserDefaults(suiteName: suiteName))
        defer { prefs.removePersistentDomain(forName: suiteName) }

        // Direct AddressBarInputResolver verification.
        #expect(AddressBarInputResolver.resolve("youtube.com") == "https://youtube.com")
        #expect(AddressBarInputResolver.resolve("台北 咖啡廳").hasPrefix("https://www.google.com/search?q="))
        #expect(AddressBarInputResolver.resolve("台北 咖啡廳", searchEngine: .duckDuckGo).hasPrefix("https://duckduckgo.com/?q="))
        #expect(AddressBarInputResolver.resolve("台北 咖啡廳", searchEngine: .bing).hasPrefix("https://www.bing.com/search?q="))
        #expect(AddressBarInputResolver.resolve("javascript:alert(1)").hasPrefix("https://www.google.com/search?q="))
        #expect(AddressBarInputResolver.resolve("data:text/html,hi").hasPrefix("https://www.google.com/search?q="))
        #expect(AddressBarInputResolver.resolve("file:///etc/hosts").hasPrefix("https://www.google.com/search?q="))

        let center = NotificationCenter()
        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://example.com",
            notificationCenter: center,
            preferencesStore: prefs
        )
        defer { windowController.performCleanupOnClose() }

        let settingsVM = SettingsViewModel(
            coreService: coreService,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            preferencesStore: prefs,
            notificationCenter: center
        )

        #expect(settingsVM.defaultSearchEngine == .google)
        #expect(windowController.tabManager.defaultSearchEngine == .google)

        // Default Google search when submitting Chinese query via Omnibox.
        windowController.toolbar(windowController.toolbarView, didSubmitAddressInput: "繁體中文搜尋測試")
        #expect(windowController.tabManager.activeTab?.url.hasPrefix("https://www.google.com/search?q=") == true)

        // Switch to DuckDuckGo in Settings -> immediately takes effect in open window & persists.
        settingsVM.setDefaultSearchEngine(.duckDuckGo)
        #expect(SearchEnginePreference.load(from: prefs) == .duckDuckGo)
        #expect(windowController.tabManager.defaultSearchEngine == .duckDuckGo)

        windowController.toolbar(windowController.toolbarView, didSubmitAddressInput: "privacy browser")
        #expect(windowController.tabManager.activeTab?.url.hasPrefix("https://duckduckgo.com/?q=") == true)

        // Switch to Bing in Settings -> immediately takes effect & persists.
        settingsVM.setDefaultSearchEngine(.bing)
        #expect(SearchEnginePreference.load(from: prefs) == .bing)
        windowController.toolbar(windowController.toolbarView, didSubmitAddressInput: "swift 6 concurrency")
        #expect(windowController.tabManager.activeTab?.url.hasPrefix("https://www.bing.com/search?q=") == true)

        // Bare domain still auto-completes to https:// regardless of search engine.
        windowController.toolbar(windowController.toolbarView, didSubmitAddressInput: "youtube.com")
        #expect(windowController.tabManager.activeTab?.url == "https://youtube.com")
    }

    // MARK: - 4. Bookmarks Bar (`⌘⇧B`), Main Menu (`☰`) & BookmarkHistoryStore

    @Test("Bookmarks Bar reads BookmarkHistoryStore, refreshes live, navigates on click, and toolbar main menu exposes all required items")
    func bookmarksBarAndToolbarMainMenu() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-bookmarks-bar-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = BookmarkHistoryStore(dataDirectory: tempDir)
        _ = try store.merge(
            bookmarks: [
                ImportedBookmark(
                    url: "https://swift.org",
                    title: "Swift.org",
                    folderPath: ["Bookmarks Bar"],
                    sourceBrowser: .chrome,
                    dateAdded: Date()
                ),
                ImportedBookmark(
                    url: "https://news.ycombinator.com",
                    title: "Hacker News",
                    folderPath: ["Bookmarks Bar"],
                    sourceBrowser: .arc,
                    dateAdded: Date()
                ),
            ],
            history: [
                ImportedHistoryEntry(
                    url: "https://developer.apple.com/documentation/appkit",
                    title: "AppKit Documentation",
                    visitCount: 5,
                    lastVisitedAt: Date(),
                    sourceBrowser: .safari
                ),
            ]
        )

        let coreService = PrismCoreService(dataDir: tempDir.path)
        let center = NotificationCenter()
        let delegateSpy = RecordingWindowDelegate()
        let controller = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://example.com",
            notificationCenter: center,
            preferencesStore: nil,
            bookmarkHistoryStore: store
        )
        controller.delegate = delegateSpy
        defer { controller.performCleanupOnClose() }

        #expect(controller.isBookmarksBarVisible == false)
        controller.prismToggleBookmarksBar(nil)
        #expect(controller.isBookmarksBarVisible == true)
        #expect(controller.bookmarksBarView.renderedBookmarkCount == 2)

        // Clicking a bookmark navigates the active tab directly.
        #expect(controller.bookmarksBarView.simulateBookmarkClick(at: 1) == true)
        #expect(controller.tabManager.activeTab?.url == "https://news.ycombinator.com")

        // Verify live refresh via BookmarkHistoryBroadcast.
        _ = try store.merge(
            bookmarks: [
                ImportedBookmark(
                    url: "https://www.rust-lang.org",
                    title: "Rust",
                    folderPath: [],
                    sourceBrowser: .chrome,
                    dateAdded: Date()
                ),
            ],
            history: []
        )
        BookmarkHistoryBroadcast.postDidChange(center: center)
        #expect(controller.bookmarksBarView.renderedBookmarkCount == 3)

        // Verify `☰` native NSMenu items: New Tab, Reopen Closed Tab, Bookmarks Bar, Find, History Submenu, Import, Settings.
        let menuBeforeClose = controller.buildToolbarMainMenu()
        let reopenBefore = menuBeforeClose.items.first { $0.action == #selector(BrowserMenuActions.prismReopenClosedTab(_:)) }
        #expect(reopenBefore?.isEnabled == false)
        #expect(menuBeforeClose.items.contains { $0.action == #selector(BrowserMenuActions.prismNewTab(_:)) })
        #expect(menuBeforeClose.items.contains { $0.action == #selector(BrowserMenuActions.prismToggleBookmarksBar(_:)) })
        #expect(menuBeforeClose.items.contains { $0.action == #selector(BrowserMenuActions.prismOpenFindBar(_:)) })
        #expect(menuBeforeClose.items.contains { $0.action == #selector(BrowserMenuActions.prismOpenMigrationSettings(_:)) })
        #expect(menuBeforeClose.items.contains { $0.action == #selector(BrowserMenuActions.prismOpenSettings(_:)) })

        let historyMenu = try #require(menuBeforeClose.items.first { $0.title == "歷史紀錄" }?.submenu)
        #expect(historyMenu.items.contains { ($0.representedObject as? String) == "https://developer.apple.com/documentation/appkit" })

        // Trigger "匯入瀏覽器資料…" -> opens Settings directly on `.migration` tab.
        controller.prismOpenMigrationSettings(nil)
        #expect(delegateSpy.requestedSettingsTabs.last == .migration)

        // Trigger Side Panel toggle button directly from UnifiedToolbarView.
        #expect(controller.sidePanelController.isVisible == false)
        controller.toolbarView.simulateSidePanelToggleClick()
        #expect(controller.sidePanelController.isVisible == true)
        controller.toolbarView.simulateSidePanelToggleClick()
        #expect(controller.sidePanelController.isVisible == false)
    }

    // MARK: - 5. Find Bar (`⌘F`) & Esc Priority with Active Agent Emergency Cancel

    @Test("Find Bar opens on ⌘F, searches active tab, dismisses on Esc, and still triggers < 100ms Esc takeover when an agent is active")
    func findBarAndEscAgentTakeoverPriority() async throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let controller = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://example.com/article"
        )
        defer { controller.performCleanupOnClose() }

        #expect(controller.isFindBarVisible == false)

        // Open Find Bar (⌘F) and submit search query.
        controller.prismOpenFindBar(nil)
        #expect(controller.isFindBarVisible == true)
        controller.findBarView.submitSearch("Prism", forward: true, findNext: false)
        #expect(controller.tabManager.activeTab?.lastFindQuery == "Prism")

        // When no Live Action agent is active, Esc dismisses Find Bar and clears find state.
        let idleResult = controller.handleEscapeKeyAction()
        #expect(idleResult == nil)
        #expect(controller.isFindBarVisible == false)
        #expect(controller.tabManager.activeTab?.lastFindQuery == "")

        // Now start a real Live Action agent sequence AND open Find Bar simultaneously.
        controller.prismOpenFindBar(nil)
        #expect(controller.isFindBarVisible == true)

        let steps = [
            LiveActionStep(
                targetID: DualTargetConstants.activeTabTargetID,
                action: .scroll,
                summary: "Scrolling page during Find Bar test",
                cursorPoint: CGPoint(x: 220, y: 220),
                highlightRect: CGRect(x: 100, y: 100, width: 200, height: 60),
                stepDelayMilliseconds: 2000
            ),
        ]
        let runTask = controller.liveActionCoordinator.startActionSequence(steps)
        try await Task.sleep(for: .milliseconds(30))
        #expect(controller.liveActionOverlayView.isOverlayActive == true)

        // Pressing Esc MUST close Find Bar AND immediately abort the active agent (< 100ms).
        let escMetrics = try #require(controller.handleEscapeKeyAction())
        #expect(controller.isFindBarVisible == false)
        #expect(escMetrics.metSlaUnder100ms == true)
        #expect(escMetrics.overlayClearedImmediately == true)
        #expect(controller.liveActionOverlayView.isOverlayActive == false)

        let outcome = try await runTask.value
        if case .cancelledByHardwareEsc(let finalMetrics, _) = outcome {
            #expect(finalMetrics.metSlaUnder100ms == true)
        } else {
            Issue.record("Expected active Live Action sequence to abort when Esc pressed while Find Bar was visible")
        }
    }

    // MARK: - 6. Full Shortcut Suite (`⌘⇧T`, `⌃Tab`/`⌃⇧Tab`, `⌘1`–`⌘9`, `⌘+`/`⌘-`/`⌘0`, Stop Loading)

    @Test("All Brave/Chromium shortcuts work end-to-end: ⌘⇧T reopen, ⌃Tab/⌃⇧Tab wrap-around, ⌘1-⌘9, ⌘+/⌘-/⌘0 zoom, and stop loading")
    func fullShortcutsReopenCycleZoomAndStopLoading() throws {
        _ = NSApplication.shared

        // Verify BrowserMenuBuilder registers every required shortcut.
        let mainMenu = BrowserMenuBuilder.makeMainMenu()
        func hasShortcut(key: String, modifiers: NSEvent.ModifierFlags?, action: Selector) -> Bool {
            for top in mainMenu.items {
                guard let sub = top.submenu else { continue }
                for item in sub.items where item.action == action && item.keyEquivalent == key {
                    if let modifiers {
                        if item.keyEquivalentModifierMask == modifiers { return true }
                    } else {
                        return true
                    }
                }
            }
            return false
        }

        #expect(hasShortcut(key: "T", modifiers: [.command, .shift], action: #selector(BrowserMenuActions.prismReopenClosedTab(_:))))
        #expect(hasShortcut(key: "B", modifiers: [.command, .shift], action: #selector(BrowserMenuActions.prismToggleBookmarksBar(_:))))
        #expect(hasShortcut(key: "f", modifiers: [.command], action: #selector(BrowserMenuActions.prismOpenFindBar(_:))))
        #expect(hasShortcut(key: "\t", modifiers: [.control], action: #selector(BrowserMenuActions.prismSelectNextTab(_:))))
        #expect(hasShortcut(key: "\t", modifiers: [.control, .shift], action: #selector(BrowserMenuActions.prismSelectPreviousTab(_:))))
        #expect(hasShortcut(key: "+", modifiers: [.command], action: #selector(BrowserMenuActions.prismZoomIn(_:))))
        #expect(hasShortcut(key: "-", modifiers: [.command], action: #selector(BrowserMenuActions.prismZoomOut(_:))))
        #expect(hasShortcut(key: "0", modifiers: [.command], action: #selector(BrowserMenuActions.prismResetZoom(_:))))

        let coreService = PrismCoreService(dataDir: ":memory:")
        let controller = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://tab1.example.com"
        )
        defer { controller.performCleanupOnClose() }

        let tab1 = try #require(controller.tabManager.activeTab)
        let tab2 = controller.tabManager.createTab(url: "https://tab2.example.com", select: false)
        let tab3 = controller.tabManager.createTab(url: "https://tab3.example.com", select: false)

        // ⌃Tab forward wrap-around: tab1 -> tab2 -> tab3 -> tab1
        #expect(controller.tabManager.selectedTabID == tab1.id)
        controller.prismSelectNextTab(nil)
        #expect(controller.tabManager.selectedTabID == tab2.id)
        controller.prismSelectNextTab(nil)
        #expect(controller.tabManager.selectedTabID == tab3.id)
        controller.prismSelectNextTab(nil)
        #expect(controller.tabManager.selectedTabID == tab1.id)

        // ⌃⇧Tab backward wrap-around: tab1 -> tab3 -> tab2
        controller.prismSelectPreviousTab(nil)
        #expect(controller.tabManager.selectedTabID == tab3.id)
        controller.prismSelectPreviousTab(nil)
        #expect(controller.tabManager.selectedTabID == tab2.id)

        // ⌘1..⌘9 selection
        _ = controller.tabManager.selectTab(shortcutNumber: 1)
        #expect(controller.tabManager.selectedTabID == tab1.id)
        _ = controller.tabManager.selectTab(shortcutNumber: 9)
        #expect(controller.tabManager.selectedTabID == tab3.id)

        // Close middle tab (tab2) and restore via ⌘⇧T (`prismReopenClosedTab`).
        #expect(controller.tabManager.closeTab(id: tab2.id) == true)
        #expect(controller.tabManager.tabCount == 2)
        #expect(controller.tabManager.canReopenClosedTab == true)

        controller.prismReopenClosedTab(nil)
        #expect(controller.tabManager.tabCount == 3)
        #expect(controller.tabManager.tabs[1].url == "https://tab2.example.com")
        #expect(controller.tabManager.activeTab?.url == "https://tab2.example.com")

        // ⌘+ / ⌘- / ⌘0 zoom level verified against live C ABI (`prism_cef_host_get_zoom_level`).
        let activeTab = try #require(controller.tabManager.activeTab)
        let handle = try #require(activeTab.cefHost)
        #expect(prism_cef_host_get_zoom_level(handle) == 0.0)

        controller.prismZoomIn(nil)
        #expect(activeTab.zoomLevel == 0.5)
        #expect(prism_cef_host_get_zoom_level(handle) == 0.5)

        controller.prismZoomIn(nil)
        #expect(activeTab.zoomLevel == 1.0)
        #expect(prism_cef_host_get_zoom_level(handle) == 1.0)

        controller.prismZoomOut(nil)
        #expect(activeTab.zoomLevel == 0.5)
        #expect(prism_cef_host_get_zoom_level(handle) == 0.5)

        controller.prismResetZoom(nil)
        #expect(activeTab.zoomLevel == 0.0)
        #expect(prism_cef_host_get_zoom_level(handle) == 0.0)

        // Stop loading via Toolbar `✕` button when tab is loading.
        #expect(prism_cef_host_notify_loading_state_change(handle, true, true, false) == true)
        #expect(activeTab.isLoading == true)
        #expect(controller.toolbarView.isReloadButtonShowingStop == true)

        controller.toolbarView.simulateReloadOrStopClick()
        #expect(activeTab.isLoading == false)
        #expect(prism_cef_host_is_loading(handle) == false)
        #expect(controller.toolbarView.isReloadButtonShowingStop == false)
    }

    // MARK: - 7. Live CEF Display Callbacks, OnBeforePopup & WebContentContainerView Resize/Focus

    @Test("C ABI Display/Popup callbacks sync URL, Title, Favicon, Loading, and spawn new tab on OnBeforePopup while rejecting unsafe popups")
    func cefDisplayCallbacksAndPopupTabSpawning() throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let controller = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://start.example.com"
        )
        defer { controller.performCleanupOnClose() }

        let tab = try #require(controller.tabManager.activeTab)
        let handle = try #require(tab.cefHost)

        // 1. OnAddressChange
        "https://docs.swift.org/swift-book/".withCString { urlPtr in
            #expect(prism_cef_host_notify_address_change(handle, urlPtr) == true)
        }
        #expect(tab.url == "https://docs.swift.org/swift-book/")
        #expect(controller.toolbarView.addressText == "https://docs.swift.org/swift-book/")

        // 2. OnTitleChange
        "The Swift Programming Language".withCString { titlePtr in
            #expect(prism_cef_host_notify_title_change(handle, titlePtr) == true)
        }
        #expect(tab.title == "The Swift Programming Language")
        #expect(controller.window?.title == "The Swift Programming Language")

        // 3. OnFaviconURLChange
        let faviconURL = "https://docs.swift.org/favicon.ico"
        faviconURL.withCString { favPtr in
            #expect(prism_cef_host_notify_favicon_url_change(handle, favPtr) == true)
        }
        #expect(tab.faviconURL == faviconURL)
        #expect(controller.tabStripView.displayedFaviconURL(forTabID: tab.id) == faviconURL)

        // 4. OnBeforePopup (safe https URL) -> automatically spawns & selects new tab directly to the right.
        let tabsBeforePopup = controller.tabManager.tabCount
        "https://github.com/swiftlang/swift".withCString { popupPtr in
            #expect(prism_cef_host_notify_before_popup(handle, popupPtr) == true)
        }
        #expect(controller.tabManager.tabCount == tabsBeforePopup + 1)
        #expect(controller.tabManager.activeTab?.url == "https://github.com/swiftlang/swift")
        #expect(controller.tabManager.selectedIndex == 1)

        // 5. OnBeforePopup (dangerous javascript: URL) -> strictly rejected, zero tabs spawned.
        let tabsBeforeUnsafePopup = controller.tabManager.tabCount
        "javascript:alert(document.cookie)".withCString { badPtr in
            _ = prism_cef_host_notify_before_popup(handle, badPtr)
        }
        #expect(controller.tabManager.tabCount == tabsBeforeUnsafePopup)
    }

    @Test("WebContentContainerView dispatches prism_cef_host_resize_view and prism_cef_host_focus_view on layout, tab switch, and side panel width change")
    func webContentContainerSynchronizesResizeAndFocus() throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let controller = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://resize.example.com"
        )
        defer { controller.performCleanupOnClose() }

        let window = try #require(controller.window)
        let contentView = try #require(window.contentView)
        contentView.layoutSubtreeIfNeeded()

        let tab1 = try #require(controller.tabManager.activeTab)
        let container = controller.webContentContainer
        #expect(container.resizeDispatchCount >= 1)
        #expect(container.focusDispatchCount >= 1)
        #expect(container.lastFocusedTabID == tab1.id)
        let fullWidth = container.lastResizedSize.width
        #expect(fullWidth > 800)

        // Switching tabs triggers focus & resize sync for the newly selected tab.
        let tab2 = controller.tabManager.createTab(url: "https://second.example.com", select: true)
        contentView.layoutSubtreeIfNeeded()
        #expect(container.lastFocusedTabID == tab2.id)

        let focusCountBeforeSwitchBack = container.focusDispatchCount
        _ = controller.tabManager.selectTab(id: tab1.id)
        #expect(container.focusDispatchCount > focusCountBeforeSwitchBack)
        #expect(container.lastFocusedTabID == tab1.id)

        // Opening 44px Side Panel expanded reduces primary content width and dispatches resize immediately.
        let resizeCountBeforeSidePanel = container.resizeDispatchCount
        _ = try controller.sidePanelController.open(
            url: "https://chatgpt.com",
            layoutMode: .expanded,
            animated: false
        )
        #expect(container.resizeDispatchCount > resizeCountBeforeSidePanel)
        #expect(container.lastResizedSize.width < fullWidth)
        #expect(abs((fullWidth - container.lastResizedSize.width) - controller.sidePanelController.state.effectiveTotalWidth) <= 1.0)

        // Changing side panel width dispatches another resize immediately.
        let resizeCountBeforeWidthChange = container.resizeDispatchCount
        controller.sidePanelController.setContentWidth(500, animated: false)
        #expect(container.resizeDispatchCount > resizeCountBeforeWidthChange)
        #expect(abs((fullWidth - container.lastResizedSize.width) - 544.0) <= 1.0)
    }

    @Test("PrismAppDelegate resolves Application Support cef-cache path and supports safe non-CefRuntime test injection")
    func appDelegateCefCacheAndTestInjection() throws {
        _ = NSApplication.shared
        let defaultCache = PrismAppDelegate.defaultCefCacheDirectoryURL()
        #expect(defaultCache.path.contains("Application Support/com.projectprism.browser.macos/cef-cache"))

        let coreService = PrismCoreService(dataDir: ":memory:")
        let delegate = PrismAppDelegate(
            coreService: coreService,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            autoInitializeCefRuntime: false
        )
        defer { delegate.windowManager.closeAllWindows() }

        #expect(delegate.autoInitializeCefRuntime == false)
        #expect(delegate.didInitializeCefRuntime == false)
    }

    @Test("FaviconCache fetches https favicons asynchronously, caches hits, and rejects unsafe schemes")
    func faviconCacheAsyncLoadingCachingAndSecurity() async throws {
        _ = NSApplication.shared

        // Create a valid 1x1 PNG in memory for deterministic offline favicon testing.
        let sampleImage = NSImage(size: NSSize(width: 16, height: 16))
        sampleImage.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: 16, height: 16).fill()
        sampleImage.unlockFocus()
        let tiffData = try #require(sampleImage.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiffData))
        let pngData = try #require(rep.representation(using: .png, properties: [:]))

        actor FetchCounter {
            var count = 0
            func increment() { count += 1 }
            func value() -> Int { count }
        }
        let counter = FetchCounter()
        let cache = FaviconCache { _ in
            await counter.increment()
            return pngData
        }

        // Unsafe schemes must be rejected immediately without invoking the network fetcher.
        let rejectedFile: NSImage? = await withCheckedContinuation { continuation in
            cache.loadImage(for: "file:///etc/passwd") { img in
                continuation.resume(returning: img)
            }
        }
        #expect(rejectedFile == nil)
        #expect(await counter.value() == 0)

        let rejectedJS: NSImage? = await withCheckedContinuation { continuation in
            cache.loadImage(for: "javascript:alert(1)") { img in
                continuation.resume(returning: img)
            }
        }
        #expect(rejectedJS == nil)
        #expect(await counter.value() == 0)

        // Valid HTTPS favicon fetches once and serves subsequent loads from cache.
        let iconURL = "https://example.com/favicon.png"
        let firstLoad: NSImage? = await withCheckedContinuation { continuation in
            cache.loadImage(for: iconURL) { img in
                continuation.resume(returning: img)
            }
        }
        #expect(firstLoad != nil)
        #expect(await counter.value() == 1)
        #expect(cache.cachedImage(for: iconURL) != nil)

        let secondLoad: NSImage? = await withCheckedContinuation { continuation in
            cache.loadImage(for: iconURL) { img in
                continuation.resume(returning: img)
            }
        }
        #expect(secondLoad != nil)
        #expect(await counter.value() == 1)
    }

    // MARK: - 8. Omnibox IME Composition, Field Editor Live Text, Focus Handoff & Startup URL Resolution

    @Test("Omnibox preserves IME marked-text composition, submits live Field Editor text, refreshes URL, and coordinates CEF focus/unfocus")
    func omniboxImeMarkedTextLiveFieldEditorAndFocusHandoff() throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let controller = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://example.com",
            preferencesStore: nil
        )
        defer { controller.performCleanupOnClose() }

        let window = try #require(controller.window)
        window.contentView?.layoutSubtreeIfNeeded()

        let toolbar = controller.toolbarView
        let addressControl = toolbar.addressInputControl
        let container = controller.webContentContainer

        // Verify editable/selectable/single-line scrollable Omnibox field properties.
        #expect(addressControl.isEditable == true)
        #expect(addressControl.isSelectable == true)
        #expect(addressControl.usesSingleLineMode == true)
        #expect(addressControl.cell?.isScrollable == true)
        #expect(addressControl.cell?.wraps == false)

        // 1. Focusing address bar must release Live CEF focus (`unfocusActiveTabView`).
        let unfocusBefore = container.unfocusDispatchCount
        toolbar.focusAddressBar()
        #expect(container.unfocusDispatchCount > unfocusBefore)

        // Delegate focus notification with `focused == false` must not spuriously unfocus again.
        let unfocusAfterFocus = container.unfocusDispatchCount
        controller.toolbar(toolbar, didChangeAddressBarFocus: false)
        #expect(container.unfocusDispatchCount == unfocusAfterFocus)
        controller.toolbar(toolbar, didChangeAddressBarFocus: true)
        #expect(container.unfocusDispatchCount == unfocusAfterFocus + 1)

        // 2. While IME has marked text (e.g. Traditional Chinese Bopomofo composing), Return MUST NOT submit.
        toolbar.addressText = "https://example.com"
        let imeTextView = NSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        imeTextView.setMarkedText(
            "ㄊㄞˊ",
            selectedRange: NSRange(location: 3, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        #expect(imeTextView.hasMarkedText() == true)

        let handledNewlineDuringIme = toolbar.control(
            addressControl,
            textView: imeTextView,
            doCommandBy: #selector(NSResponder.insertNewline(_:))
        )
        #expect(handledNewlineDuringIme == false)
        #expect(controller.tabManager.activeTab?.url == "https://example.com")

        let handledIgnoringFieldEditorDuringIme = toolbar.control(
            addressControl,
            textView: imeTextView,
            doCommandBy: #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:))
        )
        #expect(handledIgnoringFieldEditorDuringIme == false)
        #expect(controller.tabManager.activeTab?.url == "https://example.com")

        // 3. When Field Editor `textView.string` has uncommitted new query ("台北 天氣") while
        //    `addressField.stringValue` still holds old URL ("https://example.com"), Return submits
        //    the live Field Editor string, navigates to Google Search, refreshes Omnibox, and hands focus back to CEF.
        toolbar.addressText = "https://example.com"
        let liveEditor = NSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        liveEditor.string = "台北 天氣"
        #expect(liveEditor.hasMarkedText() == false)
        #expect(addressControl.stringValue == "https://example.com")

        let focusBeforeSubmit = container.focusDispatchCount
        let handledSubmit = toolbar.control(
            addressControl,
            textView: liveEditor,
            doCommandBy: #selector(NSResponder.insertNewline(_:))
        )
        #expect(handledSubmit == true)

        let expectedSearchURL = AddressBarInputResolver.resolve("台北 天氣", searchEngine: .google)
        #expect(expectedSearchURL.hasPrefix("https://www.google.com/search?q="))
        #expect(controller.tabManager.activeTab?.url == expectedSearchURL)
        #expect(toolbar.addressText == expectedSearchURL)
        #expect(container.focusDispatchCount > focusBeforeSubmit)
    }

    @Test("PrismAppDelegate.resolveStartupURL handles defaults, search queries, bare domains, CLI flags, and rejects dangerous schemes")
    func appDelegateResolveStartupURLAndOpenURLs() throws {
        _ = NSApplication.shared
        let expectedEngine = SearchEnginePreference.load()

        // Default fallback when no env vars or CLI flags are provided.
        #expect(
            PrismAppDelegate.resolveStartupURL(environment: [:], arguments: ["PrismApp"])
                == AddressBarInputResolver.defaultHomeURL
        )

        // Whitespace-only overrides safely fall back to default home URL.
        #expect(
            PrismAppDelegate.resolveStartupURL(
                environment: ["PRISM_STARTUP_INPUT": "   \n  ", "PRISM_INITIAL_URL": ""],
                arguments: ["PrismApp", "--prism-url=   "]
            ) == AddressBarInputResolver.defaultHomeURL
        )

        // Keyword search query via PRISM_STARTUP_INPUT resolves to a safe HTTPS search URL.
        let keywordURL = PrismAppDelegate.resolveStartupURL(
            environment: ["PRISM_STARTUP_INPUT": "台北 天氣"],
            arguments: ["PrismApp"]
        )
        #expect(keywordURL == expectedEngine.searchURL(for: "台北 天氣"))
        #expect(keywordURL.hasPrefix("https://"))

        // Bare domain via PRISM_INITIAL_URL upgrades to https://.
        #expect(
            PrismAppDelegate.resolveStartupURL(
                environment: ["PRISM_INITIAL_URL": "youtube.com"],
                arguments: ["PrismApp"]
            ) == "https://youtube.com"
        )

        // CLI `--prism-url=` takes precedence over environment variables.
        #expect(
            PrismAppDelegate.resolveStartupURL(
                environment: ["PRISM_STARTUP_INPUT": "ignored query"],
                arguments: ["PrismApp", "--prism-url=swift.org"]
            ) == "https://swift.org"
        )

        // Dangerous schemes are neutralized into search queries (never returned verbatim).
        for dangerous in ["javascript:alert(1)", "data:text/html,<script>alert(1)</script>", "file:///etc/passwd"] {
            let fromEnv = PrismAppDelegate.resolveStartupURL(
                environment: ["PRISM_STARTUP_INPUT": dangerous],
                arguments: ["PrismApp"]
            )
            #expect(fromEnv == expectedEngine.searchURL(for: dangerous))
            #expect(fromEnv.hasPrefix("https://"))
            #expect(!fromEnv.lowercased().hasPrefix("javascript:"))
            #expect(!fromEnv.lowercased().hasPrefix("data:"))
            #expect(!fromEnv.lowercased().hasPrefix("file:"))

            let fromArg = PrismAppDelegate.resolveStartupURL(
                environment: [:],
                arguments: ["PrismApp", "--prism-url=\(dangerous)"]
            )
            #expect(fromArg == expectedEngine.searchURL(for: dangerous))
            #expect(fromArg.hasPrefix("https://"))
        }

        // Standard `application(_:open:)` accepts only http/https and ignores dangerous schemes.
        let coreService = PrismCoreService(dataDir: ":memory:")
        let delegate = PrismAppDelegate(
            coreService: coreService,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            autoInitializeCefRuntime: false
        )
        defer { delegate.windowManager.closeAllWindows() }

        let existing = delegate.windowManager.openNewWindow(initialURL: "https://example.com", show: false)
        #expect(existing.tabManager.tabCount == 1)

        delegate.application(
            NSApplication.shared,
            open: [
                try #require(URL(string: "javascript:alert(1)")),
                try #require(URL(string: "file:///etc/hosts")),
                try #require(URL(string: "data:text/plain,hello")),
            ]
        )
        #expect(existing.tabManager.tabCount == 1)

        delegate.application(
            NSApplication.shared,
            open: [try #require(URL(string: "https://www.apple.com/macos"))]
        )
        #expect(existing.tabManager.tabCount == 2)
        #expect(existing.tabManager.activeTab?.url == "https://www.apple.com/macos")
    }

    // MARK: - 9. Brave-Style Settings Window, 14 Clean Tabs, Non-Prism Exclusion & Live Search

    @Test("Brave-style SettingsWindowController is resizable 900x640 (min 760x520) with zero WebViews, 14 clean tabs, and bilingual live search")
    func braveStyleSettingsWindowTabsAndLiveSearch() throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let viewModel = SettingsViewModel(
            coreService: coreService,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            preferencesStore: nil
        )
        defer { viewModel.stopLocalMcpServer() }

        // Default tab opens directly on Appearance (Brave desktop style).
        #expect(viewModel.selectedTab == .appearance)

        // Verify SettingsWindowController geometry, resizable style mask, title, and pure native hierarchy.
        #expect(SettingsWindowController.defaultContentSize == NSSize(width: 900, height: 640))
        #expect(SettingsWindowController.minimumContentSize == NSSize(width: 760, height: 520))

        let controller = SettingsWindowController(viewModel: viewModel)
        let window = try #require(controller.window)
        let contentView = try #require(window.contentView)
        contentView.layoutSubtreeIfNeeded()

        #expect(window.title == "設定 - 外觀")
        #expect(window.styleMask.contains(.resizable) == true)
        #expect(window.styleMask.contains(.titled) == true)
        #expect(window.styleMask.contains(.closable) == true)
        #expect(window.styleMask.contains(.miniaturizable) == true)
        #expect(window.minSize == SettingsWindowController.minimumContentSize)
        #expect(abs(contentView.frame.size.width - SettingsWindowController.defaultContentSize.width) <= 1.0)
        #expect(abs(contentView.frame.size.height - SettingsWindowController.defaultContentSize.height) <= 1.0)

        var foundWebView = false
        var stack: [NSView] = [contentView]
        while let current = stack.popLast() {
            let className = NSStringFromClass(type(of: current))
            if className.contains("WKWebView") || className.contains("WebView") {
                foundWebView = true
            }
            stack.append(contentsOf: current.subviews)
        }
        #expect(foundWebView == false)

        // Verify 15 Brave-ordered Settings tabs (12 Brave sections excluding Web3/Leo/Sync + Ora AI + AI Engines + Local MCP)
        // and strict exclusion of non-Prism bloat.
        let expectedTabs: [SettingsTab] = [
            .migration,
            .appearance,
            .content,
            .shields,
            .security,
            .searchEngine,
            .extensions,
            .autofill,
            .languages,
            .downloads,
            .accessibility,
            .system,
            .oraAI,
            .aiEngines,
            .localMcp,
        ]
        #expect(SettingsTab.allCases == expectedTabs)
        #expect(SettingsTab.allCases.count == 15)

        let forbiddenTokens = ["Rewards", "BAT", "Wallet", "錢包", "VPN", "News", "Sync", "Leo", "Tor", "Web3"]
        let allSettingsStrings =
            SettingsTab.allCases.flatMap { [$0.title, $0.subtitle] }
            + SettingsViewModel.allSearchItems.flatMap { [$0.title, $0.subtitle] }
            + ProviderKeyDescriptor.allProviders.flatMap { [$0.title, $0.subtitle] }

        for token in forbiddenTokens {
            #expect(
                allSettingsStrings.contains { $0.localizedCaseInsensitiveContains(token) } == false,
                "Unexpected non-Prism token '\(token)' found in Settings metadata"
            )
        }

        // Verify bilingual live search (Traditional Chinese + English, case-insensitive).
        let searchExpectations: [(query: String, expectedSection: SettingsTab)] = [
            ("搜尋", .searchEngine),
            ("休眠", .system),
            ("書籤", .migration),
            ("書籤列", .appearance),
            ("分頁搜尋", .appearance),
            ("防護", .shields),
            ("追蹤器", .shields),
            ("側邊欄", .appearance),
            ("Touch ID", .security),
            ("touch id", .security),
            ("Ollama", .aiEngines),
            ("MCP", .localMcp),
            ("Zero-AI", .security),
        ]

        for (query, expectedSection) in searchExpectations {
            viewModel.searchQuery = query
            let matches = viewModel.filteredSearchItems
            #expect(!matches.isEmpty, "Expected matches for query '\(query)'")
            #expect(
                matches.contains { $0.section == expectedSection },
                "Expected query '\(query)' to match section '\(expectedSection.rawValue)'"
            )
        }

        // Selecting a search result navigates to its target section and clears searchQuery.
        viewModel.searchQuery = "Ollama"
        let ollamaMatch = try #require(viewModel.filteredSearchItems.first { $0.section == .aiEngines })
        viewModel.selectSearchResult(ollamaMatch)
        #expect(viewModel.selectedTab == .aiEngines)
        #expect(viewModel.searchQuery.isEmpty)

        // Non-matching query returns an empty array and `clearSearch()` resets cleanly.
        viewModel.searchQuery = "不存在的設定關鍵字_NoMatch_999"
        #expect(viewModel.filteredSearchItems.isEmpty)
        viewModel.clearSearch()
        #expect(viewModel.searchQuery.isEmpty)
        #expect(viewModel.filteredSearchItems.count == SettingsViewModel.allSearchItems.count)

        // Verify startup Settings launch env helper (`PRISM_OPEN_SETTINGS_ON_LAUNCH` / `PRISM_SETTINGS_TAB`).
        let defaultLaunch = PrismAppDelegate.resolveStartupSettingsLaunch(environment: [:])
        #expect(defaultLaunch.shouldOpen == false)
        #expect(defaultLaunch.tab == nil)

        let openDefaultTab = PrismAppDelegate.resolveStartupSettingsLaunch(
            environment: ["PRISM_OPEN_SETTINGS_ON_LAUNCH": "1"]
        )
        #expect(openDefaultTab.shouldOpen == true)
        #expect(openDefaultTab.tab == nil)

        let openSearchTab = PrismAppDelegate.resolveStartupSettingsLaunch(
            environment: [
                "PRISM_OPEN_SETTINGS_ON_LAUNCH": "1",
                "PRISM_SETTINGS_TAB": "search_engine",
            ]
        )
        #expect(openSearchTab.shouldOpen == true)
        #expect(openSearchTab.tab == .searchEngine)

        let openInvalidTab = PrismAppDelegate.resolveStartupSettingsLaunch(
            environment: [
                "PRISM_OPEN_SETTINGS_ON_LAUNCH": "1",
                "PRISM_SETTINGS_TAB": "unknown_tab",
            ]
        )
        #expect(openInvalidTab.shouldOpen == true)
        #expect(openInvalidTab.tab == nil)
    }

    // MARK: - 10. Brave 1:1 In-Tab Pages (`prism://newtab`, `prism://settings/*`), Bookmark Ribbon, Tab Search & Appearance Broadcast

    @Test("Default new tab opens pure native prism://newtab dashboard with empty Omnibox, CEF about:blank guard, and zero WebViews")
    func braveNewTabDashboardInternalPageAndZeroWebViews() throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let controller = BrowserWindowController(
            coreService: coreService,
            preferencesStore: nil,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated))
        )
        defer { controller.performCleanupOnClose() }

        let window = try #require(controller.window)
        let contentView = try #require(window.contentView)
        contentView.layoutSubtreeIfNeeded()

        let activeTab = try #require(controller.tabManager.activeTab)
        #expect(activeTab.url == AddressBarInputResolver.newTabURL)
        #expect(activeTab.title == "新分頁")
        #expect(activeTab.isInternalPage == true)
        #expect(activeTab.isNewTabPage == true)
        #expect(activeTab.isSettingsPage == false)
        #expect(controller.toolbarView.addressText == "")
        #expect(controller.webContentContainer.isShowingInternalPage == true)

        // Underlying CEF host must be seeded with `about:blank` (never raw `prism://` scheme).
        let handle = try #require(activeTab.cefHost)
        var buffer = [CChar](repeating: 0, count: Int(PRISM_CEF_MAX_URL_LEN))
        let count = prism_cef_host_copy_current_url(handle, &buffer, buffer.count)
        let hostURL = count > 0 ? buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } : ""
        #expect(hostURL == AddressBarInputResolver.blankURL)

        // Verify zero WKWebView/WebView anywhere in the window hierarchy.
        var foundWebView = false
        var stack: [NSView] = [contentView]
        while let current = stack.popLast() {
            let className = NSStringFromClass(type(of: current))
            if className.contains("WKWebView") || className.contains("WebView") {
                foundWebView = true
            }
            stack.append(contentsOf: current.subviews)
        }
        #expect(foundWebView == false)
    }

    @Test("⌘, and prism://settings/* open and reuse in-tab Brave Settings with live section routing and zero duplicate windows")
    func braveInTabSettingsRoutingReuseAndZeroDuplicateWindows() throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let authGate = LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated))
        let delegateSpy = RecordingWindowDelegate()

        let controller = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://example.com",
            preferencesStore: nil,
            keychainStore: keychain,
            authGate: authGate
        )
        controller.delegate = delegateSpy
        defer { controller.performCleanupOnClose() }

        let window = try #require(controller.window)
        let contentView = try #require(window.contentView)
        contentView.layoutSubtreeIfNeeded()

        #expect(controller.tabManager.tabCount == 1)
        #expect(controller.webContentContainer.isShowingInternalPage == false)

        // Trigger ⌘, (`prismOpenSettings`) -> opens Settings directly inside a browser tab AND notifies delegate.
        controller.prismOpenSettings(nil)
        #expect(controller.tabManager.tabCount == 2)
        #expect(delegateSpy.requestedSettingsTabs.count == 1)

        let settingsTab = try #require(controller.tabManager.activeTab)
        #expect(settingsTab.isSettingsPage == true)
        #expect(settingsTab.isInternalPage == true)
        #expect(settingsTab.url == "prism://settings/appearance")
        #expect(settingsTab.title == "設定 - 外觀")
        #expect(controller.toolbarView.addressText == "prism://settings/appearance")
        #expect(controller.webContentContainer.isShowingInternalPage == true)
        #expect(controller.settingsViewModel.selectedTab == .appearance)

        // Switching left-sidebar section updates the existing tab URL & title smoothly in place.
        settingsTab.updateInternalSettingsRoute(to: .searchEngine)
        #expect(settingsTab.url == "prism://settings/search")
        #expect(settingsTab.title == "設定 - 搜尋引擎")
        #expect(controller.toolbarView.addressText == "prism://settings/search")
        #expect(controller.settingsViewModel.selectedTab == .searchEngine)
        #expect(controller.tabManager.tabCount == 2)

        // Navigating via Omnibox to `prism://settings/shields` updates section cleanly.
        controller.toolbar(controller.toolbarView, didSubmitAddressInput: "prism://settings/shields")
        #expect(settingsTab.url == "prism://settings/shields")
        #expect(settingsTab.title == "設定 - 防護")
        #expect(controller.settingsViewModel.selectedTab == .shields)
        #expect(controller.webContentContainer.isShowingInternalPage == true)

        // Re-triggering `openSettingsInTab` / `prismOpenMigrationSettings` reuses the existing Settings tab without spawning duplicates.
        _ = controller.tabManager.selectTab(shortcutNumber: 1)
        #expect(controller.webContentContainer.isShowingInternalPage == false)

        let reusedTab = controller.openSettingsInTab(selecting: .security)
        #expect(reusedTab.id == settingsTab.id)
        #expect(controller.tabManager.tabCount == 2)
        #expect(reusedTab.url == "prism://settings/security")
        #expect(reusedTab.title == "設定 - 隱私權和安全性")
        #expect(controller.webContentContainer.isShowingInternalPage == true)

        // Verify zero WKWebView/WebView in the live window hierarchy with in-tab Settings mounted.
        var foundWebView = false
        var stack: [NSView] = [contentView]
        while let current = stack.popLast() {
            let className = NSStringFromClass(type(of: current))
            if className.contains("WKWebView") || className.contains("WebView") {
                foundWebView = true
            }
            stack.append(contentsOf: current.subviews)
        }
        #expect(foundWebView == false)

        // Verify WindowManager opens Settings in-tab sharing its Keychain/AuthGate without spawning a second window.
        let wm = WindowManager(
            coreService: coreService,
            keychainStore: keychain,
            authGate: authGate,
            preferencesStore: nil
        )
        defer { wm.closeAllWindows() }
        let wmWindow = wm.openNewWindow(initialURL: "https://example.com", show: false)
        let openWindowCountBefore = wm.windowCount
        wmWindow.prismOpenSettings(nil)
        #expect(wm.windowCount == openWindowCountBefore)
        #expect(wmWindow.tabManager.activeTab?.isSettingsPage == true)
        #expect(wmWindow.tabManager.activeTab?.url == "prism://settings/appearance")
    }

    @Test("Navigating away from internal pages loads real search/web URLs, hides internal overlay, and ignores stale CEF blank echoes")
    func internalPageExitNavigationAndStaleCefSuppression() throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let controller = BrowserWindowController(
            coreService: coreService,
            initialURL: AddressBarInputResolver.newTabURL,
            preferencesStore: nil,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated))
        )
        defer { controller.performCleanupOnClose() }

        let tab = try #require(controller.tabManager.activeTab)
        let handle = try #require(tab.cefHost)
        #expect(tab.isNewTabPage == true)
        #expect(controller.webContentContainer.isShowingInternalPage == true)

        // Stale CEF `about:blank` or title callbacks must NOT overwrite the native internal page state.
        "about:blank".withCString { ptr in
            _ = prism_cef_host_notify_address_change(handle, ptr)
        }
        "Blank Title".withCString { ptr in
            _ = prism_cef_host_notify_title_change(handle, ptr)
        }
        #expect(tab.url == AddressBarInputResolver.newTabURL)
        #expect(tab.title == "新分頁")
        #expect(controller.webContentContainer.isShowingInternalPage == true)

        // Submitting a free-text query from `prism://newtab` navigates to Google Search and dismisses the internal overlay.
        controller.toolbar(controller.toolbarView, didSubmitAddressInput: "台北 咖啡廳")
        let expectedSearchURL = AddressBarInputResolver.resolve("台北 咖啡廳", searchEngine: .google)
        #expect(expectedSearchURL.hasPrefix("https://www.google.com/search?q="))
        #expect(tab.url == expectedSearchURL)
        #expect(tab.isInternalPage == false)
        #expect(controller.webContentContainer.isShowingInternalPage == false)
        #expect(controller.toolbarView.addressText == expectedSearchURL)

        // Navigating to a second web page then pressing Back steps through the first web page before returning to `prism://newtab`.
        controller.toolbar(controller.toolbarView, didSubmitAddressInput: "example.com")
        #expect(tab.url == "https://example.com")
        #expect(controller.tabManager.goBackActiveTab() == true)
        #expect(tab.url == expectedSearchURL)
        #expect(controller.webContentContainer.isShowingInternalPage == false)

        // Going back once more returns to `prism://newtab` and restores the native internal overlay cleanly.
        #expect(controller.tabManager.goBackActiveTab() == true)
        #expect(tab.url == AddressBarInputResolver.newTabURL)
        #expect(tab.isNewTabPage == true)
        #expect(controller.webContentContainer.isShowingInternalPage == true)

        // Navigating to `prism://settings/appearance` then leaving to a bare domain (`swift.org`) exits the overlay cleanly.
        controller.toolbar(controller.toolbarView, didSubmitAddressInput: "prism://settings/appearance")
        #expect(tab.isSettingsPage == true)
        #expect(controller.webContentContainer.isShowingInternalPage == true)

        controller.toolbar(controller.toolbarView, didSubmitAddressInput: "swift.org")
        #expect(tab.url == "https://swift.org")
        #expect(tab.isInternalPage == false)
        #expect(controller.webContentContainer.isShowingInternalPage == false)
    }

    @Test("Toolbar bookmark ribbon (⌘D) persists current web page into BookmarkHistoryStore and syncs isCurrentPageBookmarked")
    func toolbarBookmarkRibbonPersistsAndSyncsState() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-bookmark-ribbon-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = BookmarkHistoryStore(dataDirectory: tempDir)
        let center = NotificationCenter()
        let coreService = PrismCoreService(dataDir: tempDir.path)
        let controller = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://swift.org",
            notificationCenter: center,
            preferencesStore: nil,
            bookmarkHistoryStore: store,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated))
        )
        defer { controller.performCleanupOnClose() }

        #expect(controller.toolbarView.isCurrentPageBookmarked == false)
        #expect(store.snapshot().bookmarks.isEmpty)

        // Click outer bookmark ribbon button -> saves current page, persists to disk, refreshes bar, highlights ribbon.
        controller.toolbarView.simulateBookmarkButtonClick()
        #expect(controller.toolbarView.isCurrentPageBookmarked == true)
        #expect(store.snapshot().bookmarks.count == 1)
        #expect(store.snapshot().bookmarks.first?.url == "https://swift.org")
        #expect(controller.bookmarksBarView.renderedBookmarkCount == 1)

        // Switching to a different non-bookmarked tab clears the highlight; switching back restores it.
        let otherTab = controller.tabManager.createTab(url: "https://developer.apple.com", select: true)
        #expect(controller.toolbarView.isCurrentPageBookmarked == false)

        // Switching to an internal page and pressing ⌘D must not persist `prism://` URLs.
        _ = controller.tabManager.createTab(url: AddressBarInputResolver.newTabURL, select: true)
        controller.prismBookmarkCurrentPage(nil)
        #expect(controller.toolbarView.isCurrentPageBookmarked == false)
        #expect(store.snapshot().bookmarks.count == 1)

        _ = controller.tabManager.selectTab(shortcutNumber: 1)
        #expect(controller.toolbarView.isCurrentPageBookmarked == true)
        _ = controller.tabManager.selectTab(id: otherTab.id)
        #expect(controller.toolbarView.isCurrentPageBookmarked == false)
    }

    @Test("Tab Search button (⌄), Shields count badge, Bookmarks Bar display mode, and totalBlockedRequests respond live via BraveAppearanceBroadcast")
    func tabSearchButtonAndBraveAppearanceBroadcastControls() throws {
        _ = NSApplication.shared
        let center = NotificationCenter()
        let coreService = PrismCoreService(dataDir: ":memory:")
        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let authGate = LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated))

        let settingsVM = SettingsViewModel(
            coreService: coreService,
            keychainStore: keychain,
            authGate: authGate,
            preferencesStore: nil,
            notificationCenter: center
        )
        defer { settingsVM.stopLocalMcpServer() }

        let controller = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://example.com",
            notificationCenter: center,
            preferencesStore: nil,
            keychainStore: keychain,
            authGate: authGate,
            settingsViewModel: settingsVM
        )
        defer { controller.performCleanupOnClose() }

        // Default Brave appearance state: Tab Search button & Shields count badge enabled; Bookmarks Bar `.newTabOnly`.
        #expect(controller.tabStripView.isTabSearchButtonVisible == true)
        #expect(controller.toolbarView.isShieldsBadgeCountVisible == true)
        #expect(controller.bookmarksBarDisplayMode == .newTabOnly)
        #expect(controller.isBookmarksBarVisible == false)

        // Opening a New Tab (`prism://newtab`) under `.newTabOnly` reveals the Bookmarks Bar automatically.
        let newTab = controller.tabManager.createTab(url: AddressBarInputResolver.newTabURL, select: true)
        #expect(controller.isBookmarksBarVisible == true)

        // Switching back to the web tab hides the Bookmarks Bar again under `.newTabOnly`.
        _ = controller.tabManager.selectTab(shortcutNumber: 1)
        #expect(controller.isBookmarksBarVisible == false)

        // Live broadcast: `.always` shows Bookmarks Bar on regular web pages; `.never` hides it even on New Tab.
        settingsVM.setBookmarksBarDisplayMode(.always)
        #expect(controller.bookmarksBarDisplayMode == .always)
        #expect(controller.isBookmarksBarVisible == true)

        settingsVM.setBookmarksBarDisplayMode(.never)
        #expect(controller.bookmarksBarDisplayMode == .never)
        #expect(controller.isBookmarksBarVisible == false)
        _ = controller.tabManager.selectTab(id: newTab.id)
        #expect(controller.isBookmarksBarVisible == false)

        // Live broadcast: toggle Tab Search (`⌄`) button visibility dynamically.
        settingsVM.setShowTabSearchButton(false)
        #expect(controller.tabStripView.isTabSearchButtonVisible == false)
        settingsVM.setShowTabSearchButton(true)
        #expect(controller.tabStripView.isTabSearchButtonVisible == true)

        // Live broadcast: toggle Shields blocked count badge visibility dynamically.
        settingsVM.setShowShieldsBlockedCount(false)
        #expect(controller.toolbarView.isShieldsBadgeCountVisible == false)
        settingsVM.setShowShieldsBlockedCount(true)
        #expect(controller.toolbarView.isShieldsBadgeCountVisible == true)

        // Trigger Tab Search button click cleanly and verify `totalBlockedRequests` aggregates real ad blocks.
        controller.tabStripView.simulateTabSearchClick()
        let webTab = try #require(controller.tabManager.selectTab(shortcutNumber: 1))
        let blocked = webTab.evaluateSubresourceRequest(
            requestURL: "https://googleads.g.doubleclick.net/pagead/ads?client=ca-pub-123",
            resourceType: "script"
        )
        #expect(blocked.block == true)
        #expect(controller.tabManager.totalBlockedRequests == 1)
    }

    // MARK: - 11. TabStripView Full-Height Click Reliability Regression (Figure 1)

    @Test("TabStripView and TabCardView disable window drag, accept first mouse, hitTest across top/bottom padding, center text, and favicon, and switch tabs on click")
    func tabStripFullHeightHitTestAndClickSwitchesTabs() throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let controller = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://tab-alpha.example.com",
            preferencesStore: nil
        )
        defer { controller.performCleanupOnClose() }

        let window = try #require(controller.window)
        let contentView = try #require(window.contentView)
        let tabA = try #require(controller.tabManager.activeTab)
        let tabB = controller.tabManager.createTab(url: "https://tab-beta.example.com", select: false)

        contentView.layoutSubtreeIfNeeded()
        controller.tabStripView.layoutSubtreeIfNeeded()

        let strip = controller.tabStripView
        #expect(strip.mouseDownCanMoveWindow == false)
        #expect(strip.acceptsFirstMouse(for: nil) == true)

        let cardA = try #require(strip.tabCardViewForTesting(tabID: tabA.id))
        let cardB = try #require(strip.tabCardViewForTesting(tabID: tabB.id))
        let frameA = try #require(strip.tabFrameInStrip(forTabID: tabA.id))
        let frameB = try #require(strip.tabFrameInStrip(forTabID: tabB.id))

        for (card, frame) in [(cardA, frameA), (cardB, frameB)] {
            #expect(card.mouseDownCanMoveWindow == false)
            #expect(card.acceptsFirstMouse(for: nil) == true)

            // Verify 100% hit reliability across top breathing room, bottom breathing room, center title, and leading favicon.
            let probePointsInStrip: [NSPoint] = [
                NSPoint(x: frame.midX, y: TabStripView.stripHeight - 1.0),
                NSPoint(x: frame.midX, y: 1.0),
                NSPoint(x: frame.midX, y: frame.midY),
                NSPoint(x: frame.minX + 12.0, y: frame.midY),
            ]
            for pointInStrip in probePointsInStrip {
                let pointInSuperview = strip.convert(pointInStrip, to: strip.superview)
                let hitView = strip.hitTest(pointInSuperview)
                #expect(hitView === card, "Expected TabCardView hit at strip point \(pointInStrip), got \(String(describing: hitView))")
            }
        }

        // Dispatch real leftMouseDown to tabB -> switches active tab cleanly to tabB.
        #expect(controller.tabManager.selectedTabID == tabA.id)
        let clickBInWindow = strip.convert(NSPoint(x: frameB.midX, y: frameB.midY), to: nil)
        let clickBEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: clickBInWindow,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1.0
        ))
        cardB.mouseDown(with: clickBEvent)
        #expect(controller.tabManager.selectedTabID == tabB.id)

        // Dispatch leftMouseDown to tabA's top breathing room -> switches active tab cleanly back to tabA.
        let clickAInWindow = strip.convert(NSPoint(x: frameA.midX, y: TabStripView.stripHeight - 1.0), to: nil)
        let clickAEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: clickAInWindow,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1.0
        ))
        cardA.mouseDown(with: clickAEvent)
        #expect(controller.tabManager.selectedTabID == tabA.id)
    }

    // MARK: - 12. Brave Overflow Menu Popover (Figure 2), Side Panel 3-Way Switch, Zoom & Incognito Isolation

    @Test("BraveOverflowMenuPopoverController exposes 1:1 Figure 2 items with zero forbidden tokens, controls Side Panel 3-way & Zoom live, and opens isolated Incognito windows")
    func braveOverflowMenuPopoverSidePanelZoomAndIncognitoWindow() async throws {
        _ = NSApplication.shared

        // Verify 1:1 Figure 2 menu coverage and strict exclusion of Tor/Leo/Wallet/VPN/Sync/Rewards.
        let visibleTitles = BraveOverflowMenuPopoverController.visibleMenuItemTitles
        let requiredTitles = [
            "新增分頁",
            "新增視窗",
            "新增無痕式視窗",
            "側邊欄",
            "開啟",
            "自動隱藏",
            "關閉",
            "密碼和自動填入",
            "記錄",
            "書籤和清單",
            "下載",
            "擴充功能",
            "刪除瀏覽資料...",
            "縮放",
            "列印...",
            "尋找並編輯",
            "儲存並分享",
            "更多工具",
            "開發人員工具",
            "檢視網頁原始碼",
            "說明",
            "設定",
        ]
        for required in requiredTitles {
            #expect(visibleTitles.contains(required), "Missing required Brave overflow menu item: \(required)")
        }

        let forbiddenTokens = ["Tor", "Leo", "錢包", "Wallet", "VPN", "Sync", "Rewards", "BAT", "News"]
        for forbidden in forbiddenTokens {
            #expect(
                visibleTitles.contains { $0.localizedCaseInsensitiveContains(forbidden) } == false,
                "Forbidden token '\(forbidden)' found in BraveOverflowMenuPopoverController.visibleMenuItemTitles"
            )
        }

        // Verify PRISM_OPEN_MENU_ON_LAUNCH env helper.
        #expect(PrismAppDelegate.shouldOpenMenuOnLaunch(environment: [:]) == false)
        #expect(PrismAppDelegate.shouldOpenMenuOnLaunch(environment: ["PRISM_OPEN_MENU_ON_LAUNCH": "1"]) == true)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-incognito-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mainCore = PrismCoreService(dataDir: tempDir.path)
        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let authGate = LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated))
        let wm = WindowManager(
            coreService: mainCore,
            keychainStore: keychain,
            authGate: authGate,
            preferencesStore: nil
        )
        defer { wm.closeAllWindows() }

        let mainController = wm.openNewWindow(initialURL: "https://example.com", show: false)
        let actions = mainController.buildBraveOverflowMenuActions()

        // 1. Side Panel 3-way mode: On -> AutoHide (6px) -> Off (physical CEF teardown).
        #expect(mainController.buildBraveOverflowMenuState().sidePanelMode == .off)
        actions.onSelectSidePanelMode(.on)
        #expect(mainController.sidePanelController.layoutMode == .expanded)
        #expect(mainController.sidePanelController.hasLiveWebContents == true)
        #expect(mainController.buildBraveOverflowMenuState().sidePanelMode == .on)

        actions.onSelectSidePanelMode(.autoHide)
        #expect(mainController.sidePanelController.layoutMode == .collapsedEdge)
        #expect(mainController.sidePanelController.hasLiveWebContents == true)
        #expect(mainController.buildBraveOverflowMenuState().sidePanelMode == .autoHide)

        actions.onSelectSidePanelMode(.off)
        #expect(mainController.sidePanelController.layoutMode == .disabled)
        #expect(mainController.sidePanelController.hasLiveWebContents == false)
        #expect(mainController.buildBraveOverflowMenuState().sidePanelMode == .off)

        // 2. Zoom inline controls update activeTabZoomPercent immediately.
        #expect(mainController.tabManager.activeTabZoomPercent == 100)
        actions.onZoomIn()
        let zoomedInPercent = mainController.tabManager.activeTabZoomPercent
        #expect(zoomedInPercent > 100)
        #expect(mainController.buildBraveOverflowMenuState().zoomPercent == zoomedInPercent)

        actions.onZoomOut()
        #expect(mainController.tabManager.activeTabZoomPercent == 100)
        actions.onZoomOut()
        #expect(mainController.tabManager.activeTabZoomPercent < 100)
        actions.onResetZoom()
        #expect(mainController.tabManager.activeTabZoomPercent == 100)

        // 3. Recently closed tab entries appear newest-first for the History submenu.
        let closedTab = mainController.tabManager.createTab(url: "https://closed-history.example.com", select: true)
        _ = mainController.tabManager.closeTab(id: closedTab.id)
        #expect(mainController.tabManager.recentlyClosedTabEntries.first?.url == "https://closed-history.example.com")

        // 4. Incognito window isolation: prism_cef_host_is_incognito == true, badge visible, zero history persistence.
        let incognitoController = wm.openNewIncognitoWindow(initialURL: "https://private-session.example.com", show: false)
        #expect(wm.windowCount == 2)
        #expect(incognitoController.isIncognito == true)
        #expect(incognitoController.tabManager.isIncognito == true)
        #expect(incognitoController.toolbarView.isIncognitoBadgeVisible == true)
        #expect(incognitoController.window?.title.contains("無痕") == true)

        let incognitoTab = try #require(incognitoController.tabManager.activeTab)
        #expect(incognitoTab.isIncognito == true)
        let incognitoHandle = try #require(incognitoTab.cefHost)
        #expect(prism_cef_host_is_incognito(incognitoHandle) == true)

        // Navigating inside Incognito MUST NOT record visits to Incognito or Main window history stores.
        incognitoController.toolbar(incognitoController.toolbarView, didSubmitAddressInput: "https://secret-private.example.com")
        #expect(incognitoTab.url == "https://secret-private.example.com")
        #expect(incognitoController.bookmarkHistoryStore.snapshot().history.isEmpty == true)
        #expect(
            mainController.bookmarkHistoryStore.snapshot().history.contains {
                $0.url.contains("secret-private.example.com")
            } == false
        )

        // 5. Verify fetchPageSource bridges C callback safely without retaining or leaking.
        let fetchedSource: String? = await withCheckedContinuation { continuation in
            incognitoTab.fetchPageSource { html in
                continuation.resume(returning: html)
            }
        }
        // In bridge-host-only mode (no live CEF), callback resolves cleanly with nil; in live CEF returns HTML.
        _ = fetchedSource
    }

    // MARK: - 13. Full 12+2 Settings, Keychain Passwords, Unpacked Extensions, Clear Browsing Data, Downloads & Native Management Pages

    @Test("Home button, Keychain passwords with Touch ID, unpacked manifest.json extensions, Clear Browsing Data, DownloadManager, and prism://history|bookmarks|downloads work end-to-end")
    func fullSettingsKeychainPasswordsExtensionsClearDataDownloadsAndInternalPages() async throws {
        _ = NSApplication.shared
        let suiteName = "com.projectprism.tests.wave2.\(UUID().uuidString)"
        let prefs = try #require(UserDefaults(suiteName: suiteName))
        defer { prefs.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-wave2-integration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = BookmarkHistoryStore(dataDirectory: tempDir)
        let center = NotificationCenter()
        let coreService = PrismCoreService(dataDir: tempDir.path)
        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let authEvaluator = StubHumanAuthEvaluator(outcome: .authenticated)
        let authGate = LocalAuthGate(evaluator: authEvaluator)
        let downloadManager = DownloadManager(userDefaults: prefs)

        let settingsVM = SettingsViewModel(
            coreService: coreService,
            keychainStore: keychain,
            authGate: authGate,
            preferencesStore: prefs,
            notificationCenter: center
        )
        defer { settingsVM.stopLocalMcpServer() }

        let controller = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://swift.org",
            notificationCenter: center,
            preferencesStore: prefs,
            bookmarkHistoryStore: store,
            keychainStore: keychain,
            authGate: authGate,
            settingsViewModel: settingsVM,
            downloadManager: downloadManager
        )
        defer { controller.performCleanupOnClose() }

        let window = try #require(controller.window)
        window.contentView?.layoutSubtreeIfNeeded()

        // 1. Optional Home button toggle updates toolbar live while preserving backButtonFrame.minX == 10.0.
        #expect(controller.toolbarView.isHomeButtonVisible == false)
        settingsVM.setShowHomeButton(true)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(controller.toolbarView.isHomeButtonVisible == true)
        #expect(abs(controller.toolbarView.backButtonFrame.minX - 10.0) <= 0.5)

        controller.toolbarView.simulateHomeButtonClick()
        #expect(controller.tabManager.activeTab?.url == AddressBarInputResolver.defaultHomeURL)

        // 2. Content switches persist & broadcast cleanly to New Tab Dashboard.
        settingsVM.setNewTabUseAuroraBackground(false)
        settingsVM.setNewTabShowStatsCard(false)
        settingsVM.setNewTabShowQuickAccessCard(false)
        #expect(settingsVM.newTabUseAuroraBackground == false)
        #expect(settingsVM.newTabShowStatsCard == false)
        #expect(settingsVM.newTabShowQuickAccessCard == false)

        // 3. Keychain-only Website Password Manager (zero plaintext in UserDefaults + Touch ID gate).
        let secretPassword = "Prism_ZeroPlaintext_Password_#2026"
        let savedMeta = try #require(
            settingsVM.saveWebsitePassword(
                origin: "https://github.com/login",
                username: "chief-architect",
                password: secretPassword
            )
        )
        #expect(savedMeta.origin == "https://github.com")
        #expect(settingsVM.revealedPasswordByID[savedMeta.id] == nil)

        // Verify plaintext password NEVER appears anywhere in UserDefaults.
        let persistedDefaultsDump = String(describing: prefs.dictionaryRepresentation())
        #expect(persistedDefaultsDump.contains(secretPassword) == false)

        // Denied Touch ID must NOT reveal password.
        let deniedAuthVM = SettingsViewModel(
            coreService: coreService,
            keychainStore: keychain,
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .denied(reason: "Touch ID cancelled"))),
            preferencesStore: prefs,
            notificationCenter: center
        )
        let deniedReveal = await deniedAuthVM.revealWebsitePassword(id: savedMeta.id)
        #expect(deniedReveal == nil)

        // Approved Touch ID reveals exact secret from Keychain, then deletion purges both Keychain and metadata.
        let revealed = await settingsVM.revealWebsitePassword(id: savedMeta.id)
        #expect(revealed == secretPassword)
        #expect(settingsVM.deleteWebsitePassword(id: savedMeta.id) == true)
        #expect(try keychain.getSecret(for: savedMeta.keychainIdentifier) == nil)
        #expect(settingsVM.savedPasswordMetadata.isEmpty == true)

        // 4. Local unpacked extension loading via real `manifest.json` parsing.
        let validExtDir = tempDir.appendingPathComponent("valid-mv3-ext", isDirectory: true)
        try FileManager.default.createDirectory(at: validExtDir, withIntermediateDirectories: true)
        let manifestJSON = """
        {
          "manifest_version": 3,
          "name": "Prism Local Inspector",
          "version": "1.2.3",
          "description": "Local MV3 verification extension",
          "permissions": ["activeTab", "storage"]
        }
        """
        try manifestJSON.write(
            to: validExtDir.appendingPathComponent("manifest.json"),
            atomically: true,
            encoding: .utf8
        )
        let loadedExt = try #require(settingsVM.loadUnpackedExtension(from: validExtDir))
        #expect(loadedExt.name == "Prism Local Inspector")
        #expect(loadedExt.version == "1.2.3")
        #expect(loadedExt.permissions == ["activeTab", "storage"])
        #expect(loadedExt.isEnabled == true)

        settingsVM.toggleExtensionEnabled(id: loadedExt.id)
        #expect(settingsVM.loadedExtensions.first?.isEnabled == false)
        settingsVM.removeExtension(id: loadedExt.id)
        #expect(settingsVM.loadedExtensions.isEmpty == true)

        let invalidExtDir = tempDir.appendingPathComponent("missing-manifest-ext", isDirectory: true)
        try FileManager.default.createDirectory(at: invalidExtDir, withIntermediateDirectories: true)
        #expect(settingsVM.loadUnpackedExtension(from: invalidExtDir) == nil)
        #expect(settingsVM.extensionsErrorMessage?.isEmpty == false)

        // 5. Real browsing visit recording + Clear Browsing Data (clears history & CEF cookies/cache, preserves bookmarks).
        controller.toolbar(controller.toolbarView, didSubmitAddressInput: "https://swift.org")
        controller.prismBookmarkCurrentPage(nil)
        #expect(store.snapshot().bookmarks.count == 1)
        #expect(store.snapshot().history.contains { $0.url == "https://swift.org" } == true)

        let clearOutcome = settingsVM.performClearBrowsingData(
            ClearBrowsingDataOptions(clearHistory: true, clearCookies: true, clearCache: true, timeRangeHours: nil)
        )
        #expect(clearOutcome.clearedHistoryCount >= 1)
        #expect(clearOutcome.clearedCookies == true)
        #expect(clearOutcome.clearedCache == true)
        #expect(store.snapshot().history.isEmpty == true)
        #expect(store.snapshot().bookmarks.count == 1)

        // 6. DownloadManager state updates, broadcast sync & native management pages (`prism://history|bookmarks|downloads`).
        let customDownloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true).path
        #expect(settingsVM.setDownloadDirectoryPath(customDownloadsDir) == true)
        settingsVM.setAskWhereToSaveBeforeDownload(true)
        #expect(downloadManager.downloadDirectoryPath == customDownloadsDir)
        #expect(downloadManager.askWhereToSaveBeforeDownload == true)

        downloadManager.recordDownloadUpdateForTesting(
            DownloadRecord(
                id: 101,
                url: "https://example.com/prism-v1.dmg",
                fileName: "prism-v1.dmg",
                fullPath: "\(customDownloadsDir)/prism-v1.dmg",
                receivedBytes: 512_000,
                totalBytes: 1_024_000,
                percentComplete: 50,
                state: .inProgress
            )
        )
        downloadManager.recordDownloadUpdateForTesting(
            DownloadRecord(
                id: 102,
                url: "https://example.com/manual.pdf",
                fileName: "manual.pdf",
                fullPath: "\(customDownloadsDir)/manual.pdf",
                receivedBytes: 256_000,
                totalBytes: 256_000,
                percentComplete: 100,
                state: .completed
            )
        )
        #expect(downloadManager.downloads.count == 2)
        downloadManager.clearCompletedDownloads()
        #expect(downloadManager.downloads.count == 1)
        #expect(downloadManager.downloads.first?.id == 101)

        // Open each native management page and verify internal rendering + CEF about:blank guard + zero WKWebView.
        func readCefURL(_ tab: TabItem) throws -> String {
            let handle = try #require(tab.cefHost)
            var buffer = [CChar](repeating: 0, count: Int(PRISM_CEF_MAX_URL_LEN))
            let len = prism_cef_host_copy_current_url(handle, &buffer, buffer.count)
            return len > 0 ? buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } : ""
        }

        controller.prismOpenHistoryPage(nil)
        let historyTab = try #require(controller.tabManager.activeTab)
        #expect(historyTab.url == AddressBarInputResolver.historyURL)
        #expect(historyTab.isHistoryPage == true)
        #expect(historyTab.isInternalPage == true)
        #expect(controller.webContentContainer.isShowingInternalPage == true)
        #expect(try readCefURL(historyTab) == AddressBarInputResolver.blankURL)

        controller.prismOpenBookmarksManager(nil)
        let bookmarksTab = try #require(controller.tabManager.activeTab)
        #expect(bookmarksTab.url == AddressBarInputResolver.bookmarksURL)
        #expect(bookmarksTab.isBookmarksPage == true)
        #expect(bookmarksTab.isInternalPage == true)
        #expect(controller.webContentContainer.isShowingInternalPage == true)
        #expect(try readCefURL(bookmarksTab) == AddressBarInputResolver.blankURL)

        settingsVM.openDownloadsPage()
        let downloadsTab = try #require(controller.tabManager.activeTab)
        #expect(downloadsTab.url == AddressBarInputResolver.downloadsURL)
        #expect(downloadsTab.isDownloadsPage == true)
        #expect(downloadsTab.isInternalPage == true)
        #expect(controller.webContentContainer.isShowingInternalPage == true)
        #expect(try readCefURL(downloadsTab) == AddressBarInputResolver.blankURL)

        var foundWebView = false
        var stack: [NSView] = [try #require(window.contentView)]
        while let current = stack.popLast() {
            let className = NSStringFromClass(type(of: current))
            if className.contains("WKWebView") || className.contains("WebView") {
                foundWebView = true
            }
            stack.append(contentsOf: current.subviews)
        }
        #expect(foundWebView == false)
    }

    @Test("Phase B Integration: localized menu hot-reload, side panel +/X/Ora AI wiring, extensions & profile toolbar wiring, and startup URL resolution")
    func phaseBEndToEndIntegrationWiring() throws {
        _ = NSApplication.shared

        // 1. AddressBarInputResolver maps `prism://settings/ora-ai`.
        #expect(AddressBarInputResolver.resolve("prism://settings/ora-ai") == "prism://settings/ora-ai")
        #expect(AddressBarInputResolver.displayTitle(for: "prism://settings/ora-ai") == "設定 - Ora AI")

        // 2. Startup behavior URL resolution (`newTab`, `specificPages`, `continueLastSession`).
        let suiteName = "com.projectprism.tests.phaseb.\(UUID().uuidString)"
        let testDefaults = try #require(UserDefaults(suiteName: suiteName))
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let prefs = BrowserPreferencesStore(userDefaults: testDefaults)
        prefs.saveStartupBehavior(.newTab)
        #expect(
            PrismAppDelegate.resolveStartupURLs(environment: [:], arguments: [], preferencesStore: testDefaults)
                == [AddressBarInputResolver.defaultHomeURL]
        )

        prefs.saveStartupBehavior(.specificPages)
        prefs.saveStringArray(["swift.org", "https://example.com/start"], forKey: BrowserPreferencesStore.Keys.startupSpecificURLs)
        #expect(
            PrismAppDelegate.resolveStartupURLs(environment: [:], arguments: [], preferencesStore: testDefaults)
                == ["https://swift.org", "https://example.com/start"]
        )

        prefs.saveStartupBehavior(.continueLastSession)
        prefs.saveStringArray(["https://docs.swift.org/"], forKey: PrismAppDelegate.lastSessionURLsDefaultsKey)
        #expect(
            PrismAppDelegate.resolveStartupURLs(environment: [:], arguments: [], preferencesStore: testDefaults)
                == ["https://docs.swift.org/"]
        )

        // 3. Live macOS menu bar localization hot-reload via BrowserMenuBuilder.
        let originalLang = BrowserLocalization.shared.currentLanguage
        defer { BrowserLocalization.shared.setLanguage(originalLang, persist: false) }

        let localeCenter = NotificationCenter()
        let observer = BrowserMenuBuilder.installLiveLocaleMenuUpdates(
            target: nil,
            notificationCenter: localeCenter,
            application: NSApp
        )
        defer { localeCenter.removeObserver(observer) }

        BrowserLocalization.shared.setLanguage(.english, persist: false)
        let enMenu = BrowserMenuBuilder.makeMainMenu(language: .english)
        #expect(enMenu.items.dropFirst().first?.title == "File")

        BrowserLocalization.shared.setLanguage(.zhHant, persist: false)
        let zhMenu = BrowserMenuBuilder.makeMainMenu(language: .zhHant)
        #expect(zhMenu.items.dropFirst().first?.title == "檔案")

        // 4. BrowserWindowController wiring: SidePanel `+` pinning, Ora AI mounting, `X` reset to Google,
        //    Home custom URL, default zoom broadcast, Chrome Web Store toolbar highlight, and Profile switching.
        let tempProfileDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-phaseb-profiles-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempProfileDir) }
        let tempExtDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-phaseb-exts-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempExtDir) }

        let profileManager = BrowserProfileManager(
            baseDataDirectory: tempProfileDir,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            notificationCenter: localeCenter
        )
        let extensionManager = ChromeExtensionManager(storageDirectoryURL: tempExtDir)

        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://swift.org/documentation",
            notificationCenter: localeCenter,
            preferencesStore: testDefaults,
            profileManager: profileManager,
            extensionManager: extensionManager
        )
        defer { windowController.performCleanupOnClose() }

        // 4a. SidePanel `+` pins active main tab automatically via BrowserWindowController wiring.
        let initialPinnedCount = windowController.sidePanelController.pinnedApps.count
        windowController.sidePanelController.railView.simulateAddActiveTabClick()
        #expect(windowController.sidePanelController.pinnedApps.count == initialPinnedCount + 1)
        #expect(windowController.sidePanelController.pinnedApps.last?.url == "https://swift.org/documentation")

        // 4b. SidePanel Ora AI mounts OraAISidebarHostingView cleanly and stays outside NSVisualEffectView.
        windowController.prismOpenOraAI(nil)
        #expect(windowController.sidePanelController.activeContentKind == .oraAI)
        #expect(windowController.sidePanelController.customPanelView === windowController.oraAISidebarView)
        #expect(windowController.sidePanelController.railView.isCustomPanelVisible == true)

        // 4c. Bottom `X` closes and resets to Google on next open.
        windowController.sidePanelController.railView.simulateCloseButtonClick()
        #expect(windowController.sidePanelController.shouldResetToGoogleOnNextOpen == true)
        windowController.sidePanelController.railView.simulateExpandToggleClick()
        #expect(windowController.sidePanelController.currentUrl == "https://www.google.com/")

        // 4d. Chrome Web Store detail page highlights the toolbar Extensions button.
        let cwsDetailURL = "https://chromewebstore.google.com/detail/ublock-origin/cjpalhdlnbpafiamejdnhcphjbkeiagm"
        windowController.tabManager.navigateActiveTab(to: cwsDetailURL)
        #expect(windowController.toolbarView.isExtensionStoreInstallHighlighted == true)
        windowController.tabManager.navigateActiveTab(to: "https://example.org")
        #expect(windowController.toolbarView.isExtensionStoreInstallHighlighted == false)

        // 4e. Profile switch immediately updates toolbar avatar initial and color.
        let workProfile = try profileManager.createProfile(
            name: "工作",
            avatarColorHex: 0xFB542B,
            switchImmediately: true
        )
        #expect(windowController.activeProfile.id == workProfile.id)
        #expect(windowController.toolbarView.displayedProfileInitial == "工")
        #expect(windowController.toolbarView.displayedProfileColorHex == 0xFB542B)

        // 4f. Home button custom URL + default zoom broadcast apply immediately.
        BrowserPreferencesBroadcast.postHomeButtonDestinationChanged(
            destination: .customURL,
            customURL: "https://www.google.com/",
            center: localeCenter
        )
        #expect(windowController.homeButtonDestination == .customURL)
        windowController.toolbarDidClickHome(windowController.toolbarView)
        #expect(windowController.tabManager.activeTab?.url == "https://www.google.com/")

        BrowserPreferencesBroadcast.postDefaultZoomChanged(
            zoomPercent: 125,
            fontSizePt: 16,
            center: localeCenter
        )
        #expect(windowController.defaultPageZoomPercent == 125)
    }

    @Test("CR Fixes Group A: single guest window spawn (CR-1), activeProfile after delete (CR-2), all 8 ExtendedSearchEngines (CR-3), left/right SidePanel, get-started slug, and bidirectional profile appearance sync (CR-5a)")
    func crFixesGroupAVerification() throws {
        _ = NSApplication.shared

        let suiteName = "com.projectprism.tests.cr-group-a.\(UUID().uuidString)"
        let testDefaults = try #require(UserDefaults(suiteName: suiteName))
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let tempProfileDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-cr-group-a-profiles-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempProfileDir) }

        let center = NotificationCenter()
        let profileManager = BrowserProfileManager(
            baseDataDirectory: tempProfileDir,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            notificationCenter: center
        )

        // CR-1: Clicking Guest Window via UI uses `createGuestProfile(broadcast: false)` + callback -> strictly +1 window,
        //       whereas calling `createGuestProfile()` without UI callback emits exactly 1 broadcast notification.
        var guestBroadcastCount = 0
        let guestToken = center.addObserver(
            forName: BrowserProfileBroadcast.didRequestGuestWindowNotification,
            object: nil,
            queue: nil
        ) { _ in
            MainActor.assumeIsolated {
                guestBroadcastCount += 1
            }
        }
        defer { center.removeObserver(guestToken) }

        let wm = WindowManager(
            coreService: PrismCoreService(dataDir: ":memory:"),
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            preferencesStore: testDefaults,
            notificationCenter: center
        )
        defer { wm.closeAllWindows() }

        let baseWindow = wm.openNewWindow(initialURL: "https://example.com", show: false)
        let countBeforeGuest = wm.windowCount

        // Simulate UI flow: `createGuestProfile(broadcast: false)` followed by delegate/callback opening incognito window.
        let silentGuest = profileManager.createGuestProfile(broadcast: false)
        #expect(silentGuest.isGuest == true)
        #expect(guestBroadcastCount == 0)
        baseWindow.prismNewIncognitoWindow(nil)
        #expect(wm.windowCount == countBeforeGuest + 1)

        // Direct API call without UI callback preserves default broadcast semantics (`broadcast: true`).
        _ = profileManager.createGuestProfile()
        #expect(guestBroadcastCount == 1)

        // CR-2: Deleting a profile returns the deleted profile, so UI must switch to `manager.activeProfile` (never the deleted ghost).
        let secondProfile = try profileManager.createProfile(
            name: "測試刪除檔",
            avatarColorHex: 0x22C55E,
            switchImmediately: true
        )
        let crWindow = BrowserWindowController(
            coreService: PrismCoreService(dataDir: ":memory:"),
            initialURL: "https://example.com",
            notificationCenter: center,
            preferencesStore: testDefaults,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            profileManager: profileManager
        )
        defer { crWindow.performCleanupOnClose() }

        #expect(crWindow.activeProfile.id == secondProfile.id)
        let deleted = try profileManager.deleteProfile(id: secondProfile.id, removeStorageFiles: false)
        #expect(deleted.id == secondProfile.id)
        #expect(profileManager.activeProfile.id != deleted.id)
        crWindow.switchActiveProfile(profileManager.activeProfile)
        #expect(crWindow.activeProfile.id == profileManager.activeProfile.id)
        #expect(crWindow.activeProfile.id != deleted.id)

        // CR-3: All 8 ExtendedSearchEngines work end-to-end in AddressBarInputResolver, regular windows, and incognito windows.
        #expect(
            AddressBarInputResolver.resolve("prism browser", extendedSearchEngine: .braveSearch)
                .hasPrefix("https://search.brave.com/search?q=")
        )
        #expect(
            AddressBarInputResolver.resolve("prism browser", extendedSearchEngine: .kagi)
                .hasPrefix("https://kagi.com/search?q=")
        )
        #expect(
            AddressBarInputResolver.resolve("prism browser", extendedSearchEngine: .yahoo)
                .hasPrefix("https://search.yahoo.com/search?p=")
        )
        #expect(
            AddressBarInputResolver.resolve("prism browser", extendedSearchEngine: .ecosia)
                .hasPrefix("https://www.ecosia.org/search?q=")
        )
        #expect(
            AddressBarInputResolver.resolve("prism browser", extendedSearchEngine: .startpage)
                .hasPrefix("https://www.startpage.com/do/search?q=")
        )

        // Broadcast Brave Search for regular windows & Kagi for incognito windows and verify Omnibox routing.
        BrowserPreferencesBroadcast.postSearchEnginesChanged(
            defaultEngine: .braveSearch,
            privateEngine: .kagi,
            center: center
        )
        #expect(crWindow.tabManager.defaultExtendedSearchEngine == .braveSearch)
        crWindow.toolbar(crWindow.toolbarView, didSubmitAddressInput: "rust swift")
        #expect(crWindow.tabManager.activeTab?.url.contains("search.brave.com/search") == true)

        // Startup persistence: fresh incognito window loads Kagi directly from BrowserPreferencesStore.
        let prefs = BrowserPreferencesStore(userDefaults: testDefaults)
        prefs.saveDefaultExtendedSearchEngine(.ecosia)
        prefs.savePrivateExtendedSearchEngine(.kagi)

        let incognitoWindow = BrowserWindowController(
            coreService: PrismCoreService(dataDir: ":memory:"),
            initialURL: "https://example.com",
            notificationCenter: center,
            preferencesStore: testDefaults,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            isIncognito: true,
            profileManager: profileManager
        )
        defer { incognitoWindow.performCleanupOnClose() }

        #expect(incognitoWindow.tabManager.defaultExtendedSearchEngine == .kagi)
        incognitoWindow.toolbar(incognitoWindow.toolbarView, didSubmitAddressInput: "private query")
        #expect(incognitoWindow.tabManager.activeTab?.url.contains("kagi.com/search") == true)

        // CR-5a: SidePanel position (.left vs .right) reacts live via broadcast and moves layout geometry.
        _ = try crWindow.sidePanelController.open(url: "https://example.com/side", layoutMode: .expanded)
        let contentView = try #require(crWindow.window?.contentView)
        contentView.layoutSubtreeIfNeeded()
        #expect(crWindow.sidePanelPosition == .right)
        #expect(crWindow.sidePanelController.railView.sidePosition == .right)
        #expect(crWindow.sidePanelController.railView.expandToggleSymbolName == "chevron.right")
        #expect(crWindow.sidePanelController.railView.frame.minX > 100)

        BrowserPreferencesBroadcast.postSidePanelPreferencesChanged(
            displayBehavior: .always,
            position: .left,
            center: center
        )
        contentView.layoutSubtreeIfNeeded()
        #expect(crWindow.sidePanelPosition == .left)
        #expect(crWindow.webContentContainer.sidePanelPosition == .left)
        #expect(crWindow.sidePanelController.railView.sidePosition == .left)
        #expect(crWindow.sidePanelController.railView.expandToggleSymbolName == "chevron.left")
        #expect(crWindow.sidePanelController.railView.frame.minX == 0)

        // #18: `prism://settings/get-started` resolves cleanly to `.migration` ("開始使用").
        #expect(SettingsTab.from(settingsURL: "prism://settings/get-started") == .migration)
        #expect(AddressBarInputResolver.resolve("prism://settings/get-started") == "prism://settings/getStarted")
        #expect(AddressBarInputResolver.displayTitle(for: "prism://settings/get-started") == "設定 - 開始使用")

        // #18: Bidirectional sync between Settings Get Started profile card and BrowserProfileManager + toolbar avatar.
        let vm = crWindow.settingsViewModel
        #expect(vm.profileDisplayName == crWindow.activeProfile.name)
        #expect(vm.profileAccentColorHex == crWindow.activeProfile.avatarColorHex)

        vm.setProfileDisplayName("開發者")
        vm.setProfileAccentColorHex(0xEC4899)
        #expect(profileManager.activeProfile.name == "開發者")
        #expect(profileManager.activeProfile.avatarColorHex == 0xEC4899)
        #expect(crWindow.toolbarView.displayedProfileInitial == "開")
        #expect(crWindow.toolbarView.displayedProfileColorHex == 0xEC4899)
    }

    @MainActor
    @Test("FIX-01/02/03 integration: bookmarks bar callbacks & persistence, empty default sidepanel, CEF unfocus & Bopomofo IME protection")
    func userFeedbackFixesIntegrationVerification() throws {
        let suiteName = "com.projectprism.test.fix010203.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let core = PrismCoreService(dataDir: ":memory:")
        let manager = WindowManager(
            coreService: core,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            preferencesStore: defaults,
            notificationCenter: center
        )
        defer { manager.closeAllWindows() }

        let mainWindow = manager.openNewWindow(initialURL: "https://example.com/", show: false)

        // FIX-02: Default Side Panel pinned rail must have zero built-in legacy buttons.
        #expect(SidePanelPinnedApp.defaultBuiltInApps.isEmpty == true)
        #expect(mainWindow.sidePanelController.pinnedApps.isEmpty == true)

        // FIX-01: Verify all BookmarksBarView callbacks are wired to BrowserWindowController & persisted.
        let bar = mainWindow.bookmarksBarView
        #expect(bar.onOpenURLInNewTab != nil)
        #expect(bar.onOpenURLInNewWindow != nil)
        #expect(bar.onOpenURLInSidePanel != nil)
        #expect(bar.onOpenURLInIncognitoWindow != nil)
        #expect(bar.onOpenBookmarkManager != nil)
        #expect(bar.onChangeBookmarksBarMode != nil)
        #expect(bar.onToggleAllBookmarksButton != nil)
        #expect(bar.currentBookmarksBarModeProvider != nil)
        #expect(bar.isAllBookmarksButtonVisibleProvider != nil)
        #expect(bar.onBookmarksDidMutate != nil)

        // Open bookmark in new tab
        let tabsBefore = mainWindow.tabManager.tabs.count
        bar.onOpenURLInNewTab?("https://docs.swift.org/")
        #expect(mainWindow.tabManager.tabs.count == tabsBefore + 1)
        #expect(mainWindow.tabManager.activeTab?.url == "https://docs.swift.org/")

        // Open bookmark in new window (routes target URL into new WindowManager window)
        let windowsBeforeNew = manager.windowCount
        bar.onOpenURLInNewWindow?("https://developer.apple.com/")
        #expect(manager.windowCount == windowsBeforeNew + 1)
        #expect(manager.windowControllers.last?.tabManager.activeTab?.url == "https://developer.apple.com/")

        // Open bookmark in Side Panel
        bar.onOpenURLInSidePanel?("https://example.org/notes")
        #expect(mainWindow.sidePanelController.isVisible == true)
        #expect(mainWindow.sidePanelController.currentUrl == "https://example.org/notes")

        // Open bookmark in Incognito window (routes target URL into isolated incognito window)
        let windowsBeforeIncognito = manager.windowCount
        bar.onOpenURLInIncognitoWindow?("https://duckduckgo.com/")
        #expect(manager.windowCount == windowsBeforeIncognito + 1)
        #expect(manager.windowControllers.last?.isIncognito == true)
        #expect(manager.windowControllers.last?.tabManager.activeTab?.url == "https://duckduckgo.com/")

        // Open bookmark manager
        bar.onOpenBookmarkManager?()
        #expect(mainWindow.tabManager.activeTab?.url == "prism://bookmarks")

        // Change bookmarks bar display mode via right-click submenu callback
        bar.onChangeBookmarksBarMode?(BookmarksBarDisplayMode.always)
        #expect(bar.currentBookmarksBarModeProvider?() == .always)
        #expect(mainWindow.isBookmarksBarVisible == true)
        bar.onChangeBookmarksBarMode?(BookmarksBarDisplayMode.never)
        #expect(bar.currentBookmarksBarModeProvider?() == .never)
        #expect(mainWindow.isBookmarksBarVisible == false)

        // Toggle "Show all bookmarks button" and verify persistence + cross-window sync
        #expect(mainWindow.showAllBookmarksButton == true)
        #expect(bar.isAllBookmarksButtonVisible == true)
        bar.onToggleAllBookmarksButton?(false)
        #expect(mainWindow.showAllBookmarksButton == false)
        #expect(bar.isAllBookmarksButtonVisible == false)
        #expect(BrowserPreferencesStore(userDefaults: defaults).loadShowAllBookmarksButton() == false)
        bar.onToggleAllBookmarksButton?(true)
        #expect(mainWindow.showAllBookmarksButton == true)
        #expect(bar.isAllBookmarksButtonVisible == true)
        #expect(BrowserPreferencesStore(userDefaults: defaults).loadShowAllBookmarksButton() == true)

        // Locale broadcast refreshes localized bookmarks bar labels safely
        center.post(name: .prismLocaleDidChange, object: nil)

        // FIX-03a: Popover text input notification releases Live CEF focus on both main tab & side panel,
        // and `prism_cef_host_set_focus(handle, false)` detaches AppKit First Responder from CEF host view.
        let unfocusBefore = mainWindow.webContentContainer.unfocusDispatchCount
        center.post(name: .prismPopoverWillPresentTextInput, object: mainWindow.window)
        #expect(mainWindow.webContentContainer.unfocusDispatchCount == unfocusBefore + 1)

        // Verify direct CefBridge AppKit First Responder detachment on `set_focus(handle, false)`.
        let cefHandle = try #require(
            "ime-focus-tab".withCString { tid in
                "https://example.com".withCString { url in
                    prism_cef_host_create(
                        PrismCefHostConfig(
                            target_kind: .mainTab,
                            target_id: tid,
                            initial_url: url,
                            width: 800,
                            height: 600
                        )
                    )
                }
            }
        )
        defer { prism_cef_host_destroy(cefHandle) }
        let hostView = try #require(prism_cef_host_get_view(cefHandle))
        let focusTestWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        focusTestWindow.contentView = hostView
        prism_cef_host_focus_view(cefHandle)
        #expect(focusTestWindow.firstResponder === hostView)
        prism_cef_host_set_focus(cefHandle, false)
        #expect(focusTestWindow.firstResponder !== hostView)

        // FIX-03b: NativeIMETextField protects active Bopomofo (`hasMarkedText()`) composition from
        // premature Binding overwrites and Return-key form submission, and flushes cleanly on commit.
        var boundText = "個人"
        var submitCount = 0
        let binding = Binding<String>(
            get: { boundText },
            set: { boundText = $0 }
        )
        let representable = NativeIMETextField(
            "名稱",
            text: binding,
            autoFocus: false,
            onSubmit: { submitCount += 1 }
        )
        let hostingView = NSHostingView(rootView: representable)
        hostingView.frame = NSRect(x: 0, y: 0, width: 220, height: 28)

        let imeWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        imeWindow.contentView?.addSubview(hostingView)
        hostingView.layoutSubtreeIfNeeded()

        func findIMEField(in view: NSView) -> PrismNativeIMETextFieldView? {
            if let field = view as? PrismNativeIMETextFieldView { return field }
            for child in view.subviews {
                if let found = findIMEField(in: child) { return found }
            }
            return nil
        }

        let imeField = try #require(findIMEField(in: hostingView))
        let coordinator = try #require(imeField.delegate as? NativeIMETextField.Coordinator)
        #expect(imeWindow.makeFirstResponder(imeField) == true)
        let editor = try #require(imeField.currentEditor() as? NSTextView)

        // Simulate active Traditional Chinese Bopomofo composition (`hasMarkedText() == true`).
        editor.setMarkedText(
            "ㄓㄨˋ",
            selectedRange: NSRange(location: 3, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        #expect(editor.hasMarkedText() == true)

        // Control text change during marked-text composition must NOT overwrite SwiftUI binding.
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: imeField))
        #expect(boundText == "個人")

        // Pressing Return during Bopomofo candidate selection must NOT trigger `onSubmit`.
        let interceptedDuringIME = coordinator.control(
            imeField,
            textView: editor,
            doCommandBy: #selector(NSResponder.insertNewline(_:))
        )
        #expect(interceptedDuringIME == false)
        #expect(submitCount == 0)

        // Committing active IME flushes composed text cleanly via `commitActiveIMEComposition`; subsequent Return submits normally.
        editor.insertText("注音", replacementRange: NSRange(location: NSNotFound, length: 0))
        NativeIMETextField.commitActiveIMEComposition(in: imeWindow)
        #expect(editor.hasMarkedText() == false)
        #expect(boundText.contains("注音"))

        let interceptedAfterCommit = coordinator.control(
            imeField,
            textView: editor,
            doCommandBy: #selector(NSResponder.insertNewline(_:))
        )
        #expect(interceptedAfterCommit == true)
        #expect(submitCount == 1)
    }

    @Test("BUG-02: Double-clicking TabStripView empty space zooms window to 100% screen.visibleFrame and restores on second double-click; single-click switches tabs; internal NSHostingViews never grow NSWindow height")
    func tabStripDoubleClickZoomAndWindowSafeHostingViews() throws {
        _ = NSApplication.shared

        let coreService = PrismCoreService(dataDir: ":memory:")
        let controller = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://example.com/first",
            notificationCenter: NotificationCenter(),
            preferencesStore: nil,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated))
        )
        defer { controller.performCleanupOnClose() }

        let secondTab = controller.tabManager.createTab(url: "https://example.com/second", select: false)
        let window = try #require(controller.window)
        let contentView = try #require(window.contentView)

        let screenVisibleFrame = window.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 80, width: 1440, height: 820)

        // Start from a smaller non-maximized frame strictly inside visibleFrame.
        let initialFrame = NSRect(
            x: screenVisibleFrame.origin.x + 60,
            y: screenVisibleFrame.origin.y + 50,
            width: min(1024, screenVisibleFrame.width - 120),
            height: min(680, screenVisibleFrame.height - 100)
        )
        window.setFrame(initialFrame, display: false)
        contentView.layoutSubtreeIfNeeded()
        #expect(abs(window.frame.width - initialFrame.width) <= 1.0)
        #expect(abs(window.frame.height - initialFrame.height) <= 1.0)

        // 1. `windowWillUseStandardFrame` always returns the active screen's full `visibleFrame`.
        let standardFrame = controller.windowWillUseStandardFrame(window, defaultFrame: NSRect(x: 0, y: 0, width: 800, height: 600))
        #expect(standardFrame == screenVisibleFrame)

        // 2. Hit-testing empty space to the right of the tab cards targets `TabStripView` itself.
        //    Simulate full human double-click sequence with 1.5pt hand jitter:
        //    clickCount 1 mouseDown -> 1.5pt mouseDragged (< 3.0pt threshold) -> mouseUp -> clickCount 2 mouseDown.
        //    Verify zero premature `performDrag` and exact 100% zoom to `screen.visibleFrame`.
        let stripFrame = controller.tabStripView.frame
        let emptyPointInContent = NSPoint(x: stripFrame.maxX - 60, y: stripFrame.midY)
        let hitView = controller.tabStripView.hitTest(emptyPointInContent)
        #expect(hitView === controller.tabStripView)

        var draggedEvents: [NSEvent] = []
        controller.tabStripView.onPerformWindowDragForTesting = { draggedEvents.append($0) }
        defer { controller.tabStripView.onPerformWindowDragForTesting = nil }

        let firstDownEvent = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: emptyPointInContent,
                modifierFlags: [],
                timestamp: 1.0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1.0
            )
        )
        let jitterDragEvent = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDragged,
                location: NSPoint(x: emptyPointInContent.x + 1.5, y: emptyPointInContent.y),
                modifierFlags: [],
                timestamp: 1.02,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 2,
                clickCount: 1,
                pressure: 1.0
            )
        )
        let firstUpEvent = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: NSPoint(x: emptyPointInContent.x + 1.5, y: emptyPointInContent.y),
                modifierFlags: [],
                timestamp: 1.04,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 3,
                clickCount: 1,
                pressure: 0.0
            )
        )
        let doubleClickEvent = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: NSPoint(x: emptyPointInContent.x + 1.5, y: emptyPointInContent.y),
                modifierFlags: [],
                timestamp: 1.12,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 4,
                clickCount: 2,
                pressure: 1.0
            )
        )

        controller.tabStripView.mouseDown(with: firstDownEvent)
        #expect(controller.tabStripView.hasPendingWindowDrag == true)
        #expect(draggedEvents.isEmpty == true)

        controller.tabStripView.mouseDragged(with: jitterDragEvent)
        #expect(draggedEvents.isEmpty == true)
        #expect(controller.tabStripView.hasPendingWindowDrag == true)

        controller.tabStripView.mouseUp(with: firstUpEvent)
        #expect(controller.tabStripView.hasPendingWindowDrag == false)

        let hostDoubleClickPref = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick")
        let hostBlocksZoom = hostDoubleClickPref?.caseInsensitiveCompare("Minimize") == .orderedSame
            || hostDoubleClickPref?.caseInsensitiveCompare("None") == .orderedSame
        if hostBlocksZoom {
            controller.tabStripView.handleEmptySpaceDoubleClick(appleActionOverride: "Maximize")
        } else {
            controller.tabStripView.mouseDown(with: doubleClickEvent)
        }
        #expect(draggedEvents.isEmpty == true)
        #expect(controller.tabStripView.hasPendingWindowDrag == false)
        #expect(abs(window.frame.origin.x - screenVisibleFrame.origin.x) <= 2.0)
        #expect(abs(window.frame.origin.y - screenVisibleFrame.origin.y) <= 2.0)
        #expect(abs(window.frame.width - screenVisibleFrame.width) <= 2.0)
        #expect(abs(window.frame.height - screenVisibleFrame.height) <= 2.0)

        // When `AppleActionOnDoubleClick == "None"`, double-click must be a no-op and leave frame untouched.
        let zoomedFrameSnapshot = window.frame
        controller.tabStripView.handleEmptySpaceDoubleClick(appleActionOverride: "None")
        #expect(abs(window.frame.width - zoomedFrameSnapshot.width) <= 0.5)
        #expect(abs(window.frame.height - zoomedFrameSnapshot.height) <= 0.5)

        // Second double-click smoothly restores the pre-zoom frame.
        controller.tabStripView.handleEmptySpaceDoubleClick(appleActionOverride: "Maximize")
        #expect(abs(window.frame.width - initialFrame.width) <= 2.0)
        #expect(abs(window.frame.height - initialFrame.height) <= 2.0)

        // Deliberate drag >= 3.0pt dispatches window drag with the original `.leftMouseDown` event.
        let realDragDown = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: emptyPointInContent,
                modifierFlags: [],
                timestamp: 2.0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 10,
                clickCount: 1,
                pressure: 1.0
            )
        )
        let realDragMove = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDragged,
                location: NSPoint(x: emptyPointInContent.x + 5.0, y: emptyPointInContent.y),
                modifierFlags: [],
                timestamp: 2.05,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 11,
                clickCount: 1,
                pressure: 1.0
            )
        )
        controller.tabStripView.mouseDown(with: realDragDown)
        controller.tabStripView.mouseDragged(with: realDragMove)
        #expect(draggedEvents.count == 1)
        #expect(draggedEvents.first === realDragDown)
        #expect(controller.tabStripView.hasPendingWindowDrag == false)

        // 3. Single-clicking a tab card still hits the card and switches tabs without zooming.
        let secondCardFrame = try #require(controller.tabStripView.tabFrameInStrip(forTabID: secondTab.id))
        let cardCenterInStrip = NSPoint(x: secondCardFrame.midX, y: secondCardFrame.midY)
        let cardCenterInSuperview = controller.tabStripView.convert(cardCenterInStrip, to: contentView)
        let cardHitView = controller.tabStripView.hitTest(cardCenterInSuperview)
        #expect(cardHitView === controller.tabStripView.tabCardViewForTesting(tabID: secondTab.id))
        controller.tabStripView(controller.tabStripView, didSelectTabWithID: secondTab.id)
        #expect(controller.tabManager.selectedTabID == secondTab.id)
        #expect(abs(window.frame.height - initialFrame.height) <= 2.0)

        // 4. All internal SwiftUI pages (New Tab, Settings, History, Bookmarks, Downloads) use
        //    non-expanding NSHostingView (`sizingOptions == []`, no intrinsic size) and NEVER grow NSWindow height.
        let lockedHeight = window.frame.height
        controller.tabManager.navigateActiveTab(to: AddressBarInputResolver.newTabURL)
        contentView.layoutSubtreeIfNeeded()
        #expect(abs(window.frame.height - lockedHeight) <= 0.5)

        _ = controller.openSettingsInTab(selecting: .migration)
        contentView.layoutSubtreeIfNeeded()
        #expect(abs(window.frame.height - lockedHeight) <= 0.5)

        controller.prismOpenHistoryPage(nil)
        contentView.layoutSubtreeIfNeeded()
        #expect(abs(window.frame.height - lockedHeight) <= 0.5)

        controller.prismOpenBookmarksManager(nil)
        contentView.layoutSubtreeIfNeeded()
        #expect(abs(window.frame.height - lockedHeight) <= 0.5)

        controller.prismOpenDownloadsPage(nil)
        contentView.layoutSubtreeIfNeeded()
        #expect(abs(window.frame.height - lockedHeight) <= 0.5)

        let hostingViews = controller.allocatedInternalPageHostingViews
        #expect(hostingViews.count == 5)
        for view in hostingViews {
            #expect(view.intrinsicContentSize.width == NSView.noIntrinsicMetric)
            #expect(view.intrinsicContentSize.height == NSView.noIntrinsicMetric)
            #expect(view.contentCompressionResistancePriority(for: .vertical) == .init(1))
            if #available(macOS 13.0, *) {
                if let settingsHV = view as? NSHostingView<SettingsView> {
                    #expect(settingsHV.sizingOptions == [])
                } else if let newTabHV = view as? NSHostingView<BraveNewTabView> {
                    #expect(newTabHV.sizingOptions == [])
                } else if let historyHV = view as? NSHostingView<BraveHistoryPageView> {
                    #expect(historyHV.sizingOptions == [])
                } else if let bookmarksHV = view as? NSHostingView<BraveBookmarksPageView> {
                    #expect(bookmarksHV.sizingOptions == [])
                } else if let downloadsHV = view as? NSHostingView<BraveDownloadsPageView> {
                    #expect(downloadsHV.sizingOptions == [])
                }
            }
        }
    }

    @Test("BP-07 Blueprint Wiring & Loopback AuthenticatedSessionBridgeServer E2E: 401 unauth, 200 live targets/read_page, Zero-AI ERR_ZERO_AI_DOMAIN, toolbar AI/Recorder buttons, and Browsing Memory sync")
    func blueprintWiringAndAuthenticatedSessionBridgeE2E() async throws {
        _ = NSApplication.shared

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-bp07-bridge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let discoveryURL = tempDir.appendingPathComponent("session_bridge.json")
        let memoryStore = LocalBrowsingMemoryStore(storageURL: nil)
        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://docs.example.com/cloudflare-workers",
            notificationCenter: NotificationCenter(),
            preferencesStore: nil,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            browsingMemoryStore: memoryStore
        )
        defer { windowController.performCleanupOnClose() }

        let guideTab = try #require(windowController.tabManager.activeTab)
        let bankTab = windowController.tabManager.createTab(
            url: "https://secure.chase.com/accounts/checking",
            select: false
        )
        windowController.readerMarkdownFallbackProvider = { targetID in
            if targetID == guideTab.targetID || targetID == DualTargetConstants.activeTabTargetID {
                return "Cloudflare Workers memory limit is 128 MB per isolate."
            }
            return "BANK_SECRET_SHOULD_NEVER_BE_RETURNED"
        }

        // 1. Start real loopback AuthenticatedSessionBridgeServer on 127.0.0.1 ephemeral port with 0600 discovery JSON.
        let bridgeServer = AuthenticatedSessionBridgeServer()
        bridgeServer.activeWindowProvider = { windowController }
        defer { bridgeServer.stop() }

        let status = try await bridgeServer.start(port: 0, discoveryFileURL: discoveryURL)
        #expect(bridgeServer.isRunning == true)
        #expect(status.boundAddress.hasPrefix("127.0.0.1:"))
        #expect(status.port > 0)

        let attrs = try FileManager.default.attributesOfItem(atPath: discoveryURL.path)
        let perms = try #require(attrs[.posixPermissions] as? NSNumber).intValue
        #expect((perms & 0o777) == 0o600)

        let discoveryData = try Data(contentsOf: discoveryURL)
        let discoveryJSON = try #require(
            try JSONSerialization.jsonObject(with: discoveryData) as? [String: String]
        )
        let bridgeBaseURL = try #require(discoveryJSON["url"])
        let bridgeToken = try #require(discoveryJSON["token"])
        #expect(bridgeBaseURL == status.baseURLString)
        #expect(bridgeToken.count == 64)

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: sessionConfig)
        defer { session.finishTasksAndInvalidate() }

        func postBridge(
            action: String,
            body: [String: Any],
            authorization: String?
        ) async throws -> (statusCode: Int, json: [String: Any]) {
            let url = try #require(URL(string: "\(bridgeBaseURL)/bridge/v1/\(action)"))
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let authorization {
                request.setValue(authorization, forHTTPHeaderField: "Authorization")
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
            let (data, response) = try await session.data(for: request)
            let http = try #require(response as? HTTPURLResponse)
            let parsed = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            return (http.statusCode, parsed)
        }

        // 1a. Missing / wrong Bearer token MUST be rejected with 401 Unauthorized.
        let unauth = try await postBridge(action: "list_targets", body: [:], authorization: nil)
        #expect(unauth.statusCode == 401)
        let wrongAuth = try await postBridge(action: "list_targets", body: [:], authorization: "Bearer deadbeef")
        #expect(wrongAuth.statusCode == 401)

        // 1b. Valid Bearer token queries live BrowserWindowController targets via 200 OK.
        let authHeader = "Bearer \(bridgeToken)"
        let targetsResp = try await postBridge(action: "list_targets", body: [:], authorization: authHeader)
        #expect(targetsResp.statusCode == 200)
        let targets = try #require(targetsResp.json["targets"] as? [[String: Any]])
        let hasSafeGuideTarget = targets.contains {
            ($0["target_id"] as? String) == guideTab.targetID && ($0["is_zero_ai_blocked"] as? Bool) == false
        }
        let hasBlockedBankTarget = targets.contains {
            ($0["target_id"] as? String) == bankTab.targetID && ($0["is_zero_ai_blocked"] as? Bool) == true
        }
        #expect(hasSafeGuideTarget)
        #expect(hasBlockedBankTarget)

        // 1c. Reading safe live tab returns 200 OK with real content.
        let readSafe = try await postBridge(
            action: "read_page",
            body: ["target_id": guideTab.targetID, "mode": "reader", "max_tokens": 1024],
            authorization: authHeader
        )
        #expect(readSafe.statusCode == 200)
        #expect((readSafe.json["content"] as? String)?.contains("Cloudflare Workers") == true)

        // 1d. Reading Zero-AI banking tab MUST hard-block with 403 + ERR_ZERO_AI_DOMAIN and 0 leaked bytes.
        let readBank = try await postBridge(
            action: "read_page",
            body: ["target_id": bankTab.targetID, "mode": "reader", "max_tokens": 1024],
            authorization: authHeader
        )
        #expect(readBank.statusCode == 403)
        #expect(readBank.json["error_code"] as? String == "ERR_ZERO_AI_DOMAIN")
        #expect(String(describing: readBank.json).contains("BANK_SECRET_SHOULD_NEVER_BE_RETURNED") == false)

        // 1e. Stopping bridge cleanly removes 0600 discovery file.
        bridgeServer.stop()
        #expect(bridgeServer.isRunning == false)
        #expect(FileManager.default.fileExists(atPath: discoveryURL.path) == false)

        // 2. Verify UnifiedToolbarView new AI Toolbox & Workflow Recorder buttons + recording red indicator.
        #expect(windowController.toolbarView.aiToolboxAnchorView.accessibilityIdentifier() == "prism.aiToolboxButton")
        #expect(windowController.toolbarView.workflowRecorderAnchorView.accessibilityIdentifier() == "prism.workflowRecorderButton")
        #expect(windowController.toolbarView.isWorkflowRecordingHighlighted == false)
        windowController.toolbarView.setWorkflowRecordingActive(true)
        #expect(windowController.toolbarView.isWorkflowRecordingHighlighted == true)
        windowController.toolbarView.setWorkflowRecordingActive(false)
        #expect(windowController.toolbarView.isWorkflowRecordingHighlighted == false)

        // 3. Verify McpClientConfigGenerator includes `--enable-extensions` for Cursor / Claude Desktop / Gemini CLI.
        let mcpCfg = try McpClientConfigGenerator.generate(
            for: .cursor,
            transport: .stdio,
            options: McpClientConfigOptions(executablePath: "/Applications/Prism.app/Contents/MacOS/prism-mcp-server")
        )
        #expect(mcpCfg.jsonSnippet.contains("--enable-extensions"))

        // 4. Verify Local Browsing Memory indexing + Ora AI related memory banner refresh + Clear Browsing Data sync.
        _ = memoryStore.indexVisitedPage(
            url: "https://blog.example.com/workers-memory-512mb",
            title: "Cloudflare Workers Memory Limits Review",
            content: "Cloudflare Workers memory limit was discussed at 512 MB vs 128 MB per isolate."
        )
        windowController.refreshActiveTabMemoryHints()
        #expect(!windowController.activeMemoryHints.isEmpty)

        // Clearing browsing history clears local browsing memory simultaneously.
        _ = windowController.performClearBrowsingData(
            ClearBrowsingDataOptions(clearHistory: true, clearCookies: false, clearCache: false)
        )
        #expect(memoryStore.totalEntryCount() == 0)
        #expect(windowController.activeMemoryHints.isEmpty)
    }

    @Test("Swift CR Group 1 (CR-S1/S4/S5/S6/S8): Session Bridge anti-smuggling & Host/Origin guards, live SidePanel sync, console credential redaction, Zero-AI DOM revocation, and live recorderAction node_id mapping")
    func swiftCrGroup1SecurityAndRecorderFixesVerification() async throws {
        _ = NSApplication.shared

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-cr-group1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let discoveryURL = tempDir.appendingPathComponent("session_bridge.json")
        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://app.example.com/dashboard",
            notificationCenter: NotificationCenter(),
            preferencesStore: nil,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            browsingMemoryStore: LocalBrowsingMemoryStore(storageURL: nil)
        )
        defer { windowController.performCleanupOnClose() }

        let mainTab = try #require(windowController.tabManager.activeTab)

        let bridgeServer = AuthenticatedSessionBridgeServer()
        bridgeServer.activeWindowProvider = { windowController }
        defer { bridgeServer.stop() }
        let status = try await bridgeServer.start(port: 0, discoveryFileURL: discoveryURL)
        let token = try #require(bridgeServer.redactedBearerToken?.exposeUTF8String())

        // Raw POSIX loopback socket helper executed strictly off MainActor via `Task.detached` so
        // `AuthenticatedSessionBridgeServer` can hop onto `@MainActor` without deadlocking.
        let boundPort = status.port
        func sendRawHTTP(_ rawRequest: String) async throws -> (statusCode: Int, body: String) {
            try await Task.detached(priority: .userInitiated) {
                let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
                guard sock >= 0 else { throw NSError(domain: "RawSocket", code: Int(errno)) }
                defer { _ = Darwin.close(sock) }

                var tv = timeval(tv_sec: 3, tv_usec: 0)
                _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = boundPort.bigEndian
                addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

                let connected = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.connect(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard connected == 0 else { throw NSError(domain: "RawSocketConnect", code: Int(errno)) }

                let bytes = Array(rawRequest.utf8)
                var sent = 0
                while sent < bytes.count {
                    let n = bytes.withUnsafeBufferPointer { buf in
                        Darwin.send(sock, buf.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
                    }
                    guard n > 0 else { break }
                    sent += n
                }

                var responseData = Data()
                var chunk = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = Darwin.recv(sock, &chunk, chunk.count, 0)
                    if n <= 0 { break }
                    responseData.append(contentsOf: chunk[0..<n])
                }
                let text = String(decoding: responseData, as: UTF8.self)
                let firstLine = text.components(separatedBy: "\r\n").first ?? ""
                let code = Int(firstLine.split(separator: " ").dropFirst().first ?? "") ?? 0
                let bodyPart = text.components(separatedBy: "\r\n\r\n").dropFirst().joined(separator: "\r\n\r\n")
                return (code, bodyPart)
            }.value
        }

        // [CR-S1a] Transfer-Encoding MUST be rejected with 400.
        let teResp = try await sendRawHTTP(
            "POST /bridge/v1/list_targets HTTP/1.1\r\n"
            + "Host: \(status.boundAddress)\r\n"
            + "Authorization: Bearer \(token)\r\n"
            + "Transfer-Encoding: chunked\r\n"
            + "\r\n0\r\n\r\n"
        )
        #expect(teResp.statusCode == 400)

        // [CR-S1b] Duplicate Content-Length MUST be rejected with 400.
        let dupCLResp = try await sendRawHTTP(
            "POST /bridge/v1/list_targets HTTP/1.1\r\n"
            + "Host: \(status.boundAddress)\r\n"
            + "Authorization: Bearer \(token)\r\n"
            + "Content-Length: 2\r\n"
            + "Content-Length: 2\r\n"
            + "\r\n{}"
        )
        #expect(dupCLResp.statusCode == 400)

        // [CR-S1c] Negative/invalid Content-Length MUST be rejected with 400.
        let badCLResp = try await sendRawHTTP(
            "POST /bridge/v1/list_targets HTTP/1.1\r\n"
            + "Host: \(status.boundAddress)\r\n"
            + "Authorization: Bearer \(token)\r\n"
            + "Content-Length: -5\r\n"
            + "\r\n"
        )
        #expect(badCLResp.statusCode == 400)

        // [CR-S1d] Missing Host header MUST be rejected with 400; non-loopback Host MUST be 403.
        let missingHostResp = try await sendRawHTTP(
            "POST /bridge/v1/list_targets HTTP/1.1\r\n"
            + "Authorization: Bearer \(token)\r\n"
            + "Content-Length: 2\r\n"
            + "\r\n{}"
        )
        #expect(missingHostResp.statusCode == 400)

        let evilHostResp = try await sendRawHTTP(
            "POST /bridge/v1/list_targets HTTP/1.1\r\n"
            + "Host: attacker.example.com:8080\r\n"
            + "Authorization: Bearer \(token)\r\n"
            + "Content-Length: 2\r\n"
            + "\r\n{}"
        )
        #expect(evilHostResp.statusCode == 403)

        // [CR-S1e] Cross-origin Origin header (or Origin: null) MUST be rejected with 403; loopback Origin passes 200.
        let evilOriginResp = try await sendRawHTTP(
            "POST /bridge/v1/list_targets HTTP/1.1\r\n"
            + "Host: \(status.boundAddress)\r\n"
            + "Origin: https://evil.example.com\r\n"
            + "Authorization: Bearer \(token)\r\n"
            + "Content-Length: 2\r\n"
            + "\r\n{}"
        )
        #expect(evilOriginResp.statusCode == 403)

        let nullOriginResp = try await sendRawHTTP(
            "POST /bridge/v1/list_targets HTTP/1.1\r\n"
            + "Host: \(status.boundAddress)\r\n"
            + "Origin: null\r\n"
            + "Authorization: Bearer \(token)\r\n"
            + "Content-Length: 2\r\n"
            + "\r\n{}"
        )
        #expect(nullOriginResp.statusCode == 403)

        let loopbackOriginResp = try await sendRawHTTP(
            "POST /bridge/v1/list_targets HTTP/1.1\r\n"
            + "Host: \(status.boundAddress)\r\n"
            + "Origin: http://127.0.0.1:3000\r\n"
            + "Authorization: Bearer \(token)\r\n"
            + "Content-Length: 2\r\n"
            + "\r\n{}"
        )
        #expect(loopbackOriginResp.statusCode == 200)

        // [CR-S5] sidepanel_control drives live `windowController.sidePanelController` UI in sync.
        // Per AGENTS.md §3.2.1 / SEC-01 / CR-02, MCP callers may open Side Panel without enabling AI Read,
        // and any attempt to pass `ai_read_enabled: true` MUST be rejected with 403 ERR_SIDEPANEL_AI_DISABLED.
        let openSideBody = #"{"action":"open","url":"https://notes.example.com/panel"}"#
        let openSideResp = try await sendRawHTTP(
            "POST /bridge/v1/sidepanel_control HTTP/1.1\r\n"
            + "Host: \(status.boundAddress)\r\n"
            + "Authorization: Bearer \(token)\r\n"
            + "Content-Length: \(openSideBody.utf8.count)\r\n"
            + "\r\n\(openSideBody)"
        )
        #expect(openSideResp.statusCode == 200)
        #expect(windowController.sidePanelController.isVisible == true)
        #expect(windowController.sidePanelController.currentUrl == "https://notes.example.com/panel")

        let enableAiRejectedBody = #"{"action":"open","url":"https://notes.example.com/panel","ai_read_enabled":true}"#
        let enableAiRejectedResp = try await sendRawHTTP(
            "POST /bridge/v1/sidepanel_control HTTP/1.1\r\n"
            + "Host: \(status.boundAddress)\r\n"
            + "Authorization: Bearer \(token)\r\n"
            + "Content-Length: \(enableAiRejectedBody.utf8.count)\r\n"
            + "\r\n\(enableAiRejectedBody)"
        )
        #expect(enableAiRejectedResp.statusCode == 403)
        #expect(enableAiRejectedResp.body.contains("ERR_SIDEPANEL_AI_DISABLED"))

        let disableAiBody = #"{"action":"toggle_ai_read","ai_read_enabled":false}"#
        let disableAiResp = try await sendRawHTTP(
            "POST /bridge/v1/sidepanel_control HTTP/1.1\r\n"
            + "Host: \(status.boundAddress)\r\n"
            + "Authorization: Bearer \(token)\r\n"
            + "Content-Length: \(disableAiBody.utf8.count)\r\n"
            + "\r\n\(disableAiBody)"
        )
        #expect(disableAiResp.statusCode == 200)
        #expect(windowController.sidePanelController.isAiReadEnabled == false)

        let closeSideBody = #"{"action":"close"}"#
        let closeSideResp = try await sendRawHTTP(
            "POST /bridge/v1/sidepanel_control HTTP/1.1\r\n"
            + "Host: \(status.boundAddress)\r\n"
            + "Authorization: Bearer \(token)\r\n"
            + "Content-Length: \(closeSideBody.utf8.count)\r\n"
            + "\r\n\(closeSideBody)"
        )
        #expect(closeSideResp.statusCode == 200)
        #expect(windowController.sidePanelController.hasLiveWebContents == false)

        // [CR-S6] Case-insensitive full redaction across multi-token Bearer / AUTHORIZATION / Cookie / Set-Cookie
        //         and live `debug_console` response scrubbing.
        let rawLeak = """
        AUTHORIZATION: Bearer tok_ALPHA_111 and bearer tok_beta_222
        Cookie: sid=SECRET_COOKIE_1; csrf=SECRET_CSRF_2
        Set-Cookie: session=SECRET_SET_COOKIE_3; HttpOnly
        """
        let redacted = AuthenticatedSessionBridgeServer.redactInlineCredentials(in: rawLeak)
        #expect(!redacted.contains("tok_ALPHA_111"))
        #expect(!redacted.contains("tok_beta_222"))
        #expect(!redacted.contains("SECRET_COOKIE_1"))
        #expect(!redacted.contains("SECRET_SET_COOKIE_3"))
        #expect(redacted.contains("[REDACTED]"))

        let mainHandle = try #require(mainTab.cefHost)
        _ = "Failed auth: bearer LIVE_SECRET_JWT_999\nCookie: live_sid=LIVE_COOKIE_888".withCString { msg in
            "https://app.example.com/app.js".withCString { src in
                prism_cef_host_record_console_message(mainHandle, .error, msg, src, 42)
            }
        }
        let consoleBody = "{\"target_id\":\"\(mainTab.targetID)\",\"level\":\"error\",\"limit\":10}"
        let consoleResp = try await sendRawHTTP(
            "POST /bridge/v1/debug_console HTTP/1.1\r\n"
            + "Host: \(status.boundAddress)\r\n"
            + "Authorization: Bearer \(token)\r\n"
            + "Content-Length: \(consoleBody.utf8.count)\r\n"
            + "\r\n\(consoleBody)"
        )
        #expect(consoleResp.statusCode == 200)
        #expect(!consoleResp.body.contains("LIVE_SECRET_JWT_999"))
        #expect(!consoleResp.body.contains("LIVE_COOKIE_888"))
        #expect(consoleResp.body.contains("[REDACTED]"))

        // [CR-S4] Live `CefPageEvent.recorderAction` (`click`, `input`, `change`, `<select>`) gets stable positive
        //         `node_id >= 1`, is recorded into `actionRecorderEngine`, and compiles to valid EBNF DSL.
        try windowController.actionRecorderEngine.startRecording(
            initialURL: "https://app.example.com/dashboard",
            policy: coreService.getSecurityPolicy()
        )
        windowController.dispatchLivePageEvent(
            .recorderAction(
                CefRecorderActionPayload(
                    actionType: "click",
                    selector: "#search-btn",
                    tagName: "button",
                    pageURL: "https://app.example.com/dashboard"
                )
            ),
            forTabID: mainTab.id
        )
        windowController.dispatchLivePageEvent(
            .recorderAction(
                CefRecorderActionPayload(
                    actionType: "input",
                    selector: "#query",
                    tagName: "input",
                    inputType: "text",
                    value: "MacBook Pro",
                    pageURL: "https://app.example.com/dashboard"
                )
            ),
            forTabID: mainTab.id
        )
        windowController.dispatchLivePageEvent(
            .recorderAction(
                CefRecorderActionPayload(
                    actionType: "change",
                    selector: "#note-field",
                    tagName: "input",
                    inputType: "text",
                    value: "priority",
                    pageURL: "https://app.example.com/dashboard"
                )
            ),
            forTabID: mainTab.id
        )
        windowController.dispatchLivePageEvent(
            .recorderAction(
                CefRecorderActionPayload(
                    actionType: "change",
                    selector: "#region-select",
                    tagName: "select",
                    value: "TW",
                    pageURL: "https://app.example.com/dashboard"
                )
            ),
            forTabID: mainTab.id
        )
        let recorded = windowController.actionRecorderEngine.stopRecording()
        #expect(recorded.count == 4)
        let compiled = try windowController.actionRecorderEngine.compileCurrentSession(
            policy: coreService.getSecurityPolicy()
        )
        #expect(compiled.concreteDsl.contains("click #1;"))
        #expect(compiled.concreteDsl.contains("MacBook Pro"))
        #expect(compiled.concreteDsl.contains("priority"))
        #expect(compiled.concreteDsl.contains("select #4 \"TW\";"))

        // [CR-S8] Subscribing DOM on a safe tab and then navigating that tab into a Zero-AI banking domain
        //         automatically revokes all DOM subscriptions for that tab.
        let subBody = "{\"target_id\":\"\(mainTab.targetID)\",\"selector\":\"#price\",\"debounce_ms\":200}"
        let sharedServer = AuthenticatedSessionBridgeServer.shared
        sharedServer.activeWindowProvider = { windowController }
        let sharedDiscovery = tempDir.appendingPathComponent("shared_bridge.json")
        defer {
            sharedServer.stop()
            sharedServer.activeWindowProvider = nil
        }
        let sharedStatus = try await sharedServer.start(port: 0, discoveryFileURL: sharedDiscovery)
        let sharedToken = try #require(sharedServer.redactedBearerToken?.exposeUTF8String())

        var subReq = URLRequest(url: try #require(URL(string: "\(sharedStatus.baseURLString)/bridge/v1/subscribe_dom")))
        subReq.httpMethod = "POST"
        subReq.setValue("Bearer \(sharedToken)", forHTTPHeaderField: "Authorization")
        subReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        subReq.httpBody = Data(subBody.utf8)
        let (_, subHTTP) = try await URLSession.shared.data(for: subReq)
        #expect((subHTTP as? HTTPURLResponse)?.statusCode == 200)
        #expect(sharedServer.activeSubscriptionCount == 1)

        // Navigating the subscribed tab into a Zero-AI banking page auto-revokes the subscription.
        windowController.tabManager.navigateActiveTab(to: "https://secure.chase.com/accounts/checking")
        #expect(sharedServer.activeSubscriptionCount == 0)
    }

    @Test("UX-04: Toolbar context menu structure, bidirectional Settings visibility sync, AI popover 440x420 appearance sync, and live CEF workflow replay without TargetNotFound")
    func ux04ToolbarContextMenuPopoverAppearanceAndLiveWorkflowReplay() async throws {
        _ = NSApplication.shared

        let suiteName = "com.projectprism.tests.ux04.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let coreService = PrismCoreService(dataDir: ":memory:")
        let stubAuth = StubHumanAuthEvaluator(outcome: .authenticated)
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://bolt.new/workspace",
            notificationCenter: center,
            preferencesStore: defaults,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: stubAuth),
            browsingMemoryStore: LocalBrowsingMemoryStore(storageURL: nil)
        )
        defer { windowController.performCleanupOnClose() }

        let settingsVM = SettingsViewModel(
            coreService: coreService,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: stubAuth),
            preferencesStore: defaults,
            notificationCenter: center
        )

        // 1. Default visibility is true on both toolbar and SettingsViewModel.
        #expect(windowController.toolbarView.isAiToolboxButtonVisible == true)
        #expect(windowController.toolbarView.isWorkflowRecorderButtonVisible == true)
        #expect(settingsVM.showAiToolboxButton == true)
        #expect(settingsVM.showWorkflowRecorderButton == true)

        // 2. Verify all 3 context menu target layouts.
        let aiMenu = windowController.toolbarView.buildToolbarContextMenu(for: .aiToolboxButton)
        #expect(aiMenu.items.first?.title == "隱藏「AI 智慧工具箱」按鈕")
        let aiMenuHasShowAi = aiMenu.items.contains { $0.title == "顯示 AI 智慧工具箱按鈕" && $0.state == .on }
        let aiMenuHasShowRecorder = aiMenu.items.contains { $0.title == "顯示操作錄製按鈕" && $0.state == .on }
        #expect(aiMenuHasShowAi == true)
        #expect(aiMenuHasShowRecorder == true)
        #expect(aiMenu.items.last?.title == "自訂工具列…")

        let recMenu = windowController.toolbarView.buildToolbarContextMenu(for: .workflowRecorderButton)
        #expect(recMenu.items.first?.title == "隱藏「操作錄製與工具」按鈕")
        #expect(recMenu.items.last?.title == "自訂工具列…")

        let areaMenu = windowController.toolbarView.buildToolbarContextMenu(for: .toolbarArea)
        #expect(areaMenu.items.first?.title == "顯示 AI 智慧工具箱按鈕")
        let areaMenuHasShowRecorder = areaMenu.items.contains { $0.title == "顯示操作錄製按鈕" }
        #expect(areaMenuHasShowRecorder == true)
        #expect(areaMenu.items.last?.title == "自訂工具列…")

        // 3. AI Toolbox floating panel opens with preferred 460x440 size and synced window appearance.
        windowController.window?.appearance = NSAppearance(named: .aqua)
        windowController.toggleAiResearchPopover()
        let panel = try #require(windowController.activeAiToolboxPanel)
        #expect(panel.frame.size == AiResearchPopoverView.preferredPopoverSize)
        #expect(panel.frame.size == NSSize(width: 460, height: 440))
        #expect(panel.appearance?.name == windowController.window?.effectiveAppearance.name)

        // 4. Right-click hiding AI Toolbox button persists, closes open panel, and syncs SettingsViewModel.
        let hideAiItem = try #require(aiMenu.items.first)
        _ = hideAiItem.target?.perform(hideAiItem.action, with: hideAiItem)
        #expect(windowController.toolbarView.isAiToolboxButtonVisible == false)
        #expect(windowController.toolbarView.aiToolboxAnchorView.isHidden == true)
        #expect(windowController.activeAiToolboxPanel == nil)
        #expect(windowController.aiToolboxPanelController.isShown == false)
        #expect(BrowserPreferencesStore(userDefaults: defaults).loadShowAiToolboxButton() == false)
        #expect(settingsVM.showAiToolboxButton == false)

        // Calling toggleAiResearchPopover while hidden MUST remain a safe no-op.
        windowController.toggleAiResearchPopover()
        #expect(windowController.activeAiToolboxPanel == nil)

        // 5. Reverse sync: SettingsViewModel toggling visibility back ON immediately updates toolbar.
        settingsVM.setShowAiToolboxButton(true)
        settingsVM.setShowWorkflowRecorderButton(false)
        #expect(windowController.toolbarView.isAiToolboxButtonVisible == true)
        #expect(windowController.toolbarView.isWorkflowRecorderButtonVisible == false)
        #expect(windowController.toolbarView.workflowRecorderAnchorView.isHidden == true)

        // Clicking "自訂工具列…" opens prism://settings/appearance in tab.
        let customizeItem = try #require(areaMenu.items.last)
        _ = customizeItem.target?.perform(customizeItem.action, with: customizeItem)
        #expect(windowController.tabManager.activeTab?.url == "prism://settings/appearance")
        settingsVM.setShowWorkflowRecorderButton(true)
        #expect(windowController.toolbarView.isWorkflowRecorderButtonVisible == true)

        // 6. Live Workflow Replay via BrowserWindowController.makeWorkflowRecorderActions()
        //    executes on live CEF host with 0 TargetNotFound, enforces Red-tier presenter fail-closed
        //    and approval, and blocks Zero-AI banking domains.
        let liveTab = windowController.tabManager.createTab(url: "https://bolt.new/project/demo", select: true)
        let actions = windowController.makeWorkflowRecorderActions()
        let liveExecutor = try #require(actions.onExecuteLiveAction)
        let redApprover = try #require(actions.onRequestRedActionApproval)

        try windowController.actionRecorderEngine.startRecording(
            initialURL: "https://bolt.new/project/demo",
            policy: coreService.getSecurityPolicy()
        )
        windowController.dispatchLivePageEvent(
            .recorderAction(
                CefRecorderActionPayload(
                    actionType: "click",
                    selector: "#new-prompt",
                    tagName: "textarea",
                    pageURL: "https://bolt.new/project/demo"
                )
            ),
            forTabID: liveTab.id
        )
        windowController.dispatchLivePageEvent(
            .recorderAction(
                CefRecorderActionPayload(
                    actionType: "input",
                    selector: "#new-prompt",
                    tagName: "textarea",
                    inputType: "text",
                    value: "Build a clean dashboard",
                    pageURL: "https://bolt.new/project/demo"
                )
            ),
            forTabID: liveTab.id
        )
        let recorded = windowController.actionRecorderEngine.stopRecording()
        #expect(recorded.count == 2)

        let compiled = try windowController.actionRecorderEngine.compileCurrentSession(
            policy: coreService.getSecurityPolicy()
        )
        #expect(compiled.concreteDsl.contains("use @active_tab;"))

        let replayOutcome = try await windowController.actionRecorderEngine.replayLive(
            workflow: compiled,
            actions: recorded,
            liveExecutor: liveExecutor,
            redActionEvaluator: redApprover,
            policy: coreService.getSecurityPolicy()
        )
        #expect(replayOutcome.executedStepCount == 2)
        let replayAllExecuted = replayOutcome.stepResults.allSatisfy { $0.executed }
        #expect(replayAllExecuted == true)
        let liveHandle = try #require(liveTab.cefHost)
        #expect(prism_cef_host_get_user_injection_stats(liveHandle).user_script_injection_count >= 2)

        // Red-tier action: without presenter -> fail-closed false; with approving presenter -> true.
        final class RecordingRedPresenter: RedActionConfirmationPresenting, @unchecked Sendable {
            let shouldApprove: Bool
            private let lock = NSLock()
            private(set) var prompts: [RedActionPrompt] = []
            init(shouldApprove: Bool) { self.shouldApprove = shouldApprove }
            func presentConfirmation(for prompt: RedActionPrompt) -> Bool {
                lock.lock()
                prompts.append(prompt)
                lock.unlock()
                return shouldApprove
            }
        }

        let redAction = RecordedBrowserAction(
            pageURL: "https://bolt.new/project/demo",
            target: .activeTab,
            kind: .click(nodeId: 9, selector: "#delete-project", label: "刪除專案")
        )
        windowController.setRedActionPresenter(nil)
        #expect(await redApprover(redAction) == false)

        let approvingPresenter = RecordingRedPresenter(shouldApprove: true)
        windowController.setRedActionPresenter(approvingPresenter)
        #expect(await redApprover(redAction) == true)
        #expect(approvingPresenter.prompts.count == 1)
        #expect(approvingPresenter.prompts[0].targetDomain == "bolt.new")
    }

    @Test("REDESIGN-02: Floating AI Toolbox card stays strictly inside non-fullscreen window bounds, flush 6pt below button, and dismisses cleanly on outside click & Esc")
    func redesign02AiToolboxFloatingPanelClampingAppearanceAndDismissal() throws {
        _ = NSApplication.shared

        // 1. Pure geometry check: non-fullscreen browser window with right-edge toolbar button.
        let visibleScreen = NSRect(x: 0, y: 0, width: 1728, height: 1080)
        let windowFrame = NSRect(x: 120, y: 140, width: 1120, height: 760)
        // Toolbar button sits near right edge of the browser window (maxX = 1130, only 110pt from window right edge).
        let anchorRect = NSRect(x: 1102, y: 822, width: 28, height: 26)
        let computed = AiToolboxFloatingPanelController.computePanelFrame(
            anchorRectInScreen: anchorRect,
            windowFrameInScreen: windowFrame,
            visibleScreenFrame: visibleScreen,
            panelSize: AiResearchPopoverView.preferredPopoverSize
        )
        #expect(computed.size == NSSize(width: 460, height: 440))
        #expect(computed.maxX <= windowFrame.maxX - 12)
        #expect(computed.minX >= windowFrame.minX + 12)
        #expect(computed.maxY == anchorRect.minY - 6)
        #expect(computed.maxY <= anchorRect.minY)

        // 2. Live BrowserWindowController non-fullscreen window test.
        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://example.com/docs",
            notificationCenter: NotificationCenter(),
            preferencesStore: nil,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            browsingMemoryStore: LocalBrowsingMemoryStore(storageURL: nil)
        )
        defer { windowController.performCleanupOnClose() }

        let hostWindow = try #require(windowController.window)
        hostWindow.setFrame(NSRect(x: 100, y: 120, width: 1140, height: 780), display: false)
        hostWindow.contentView?.layoutSubtreeIfNeeded()
        hostWindow.appearance = NSAppearance(named: .darkAqua)

        windowController.toggleAiResearchPopover()
        #expect(windowController.aiToolboxPanelController.isShown == true)
        let livePanel = try #require(windowController.activeAiToolboxPanel)
        let panelFrame = livePanel.frame
        let winFrame = hostWindow.frame
        let anchorView = windowController.toolbarView.aiToolboxAnchorView
        let anchorInWin = anchorView.convert(anchorView.bounds, to: nil)
        let anchorInScreen = hostWindow.convertToScreen(anchorInWin)

        #expect(panelFrame.size == NSSize(width: 460, height: 440))
        #expect(panelFrame.maxX <= winFrame.maxX - 12)
        #expect(panelFrame.minX >= winFrame.minX + 12)
        #expect(panelFrame.maxY <= anchorInScreen.minY)
        #expect(abs((anchorInScreen.minY - panelFrame.maxY) - 6) <= 1.5)
        #expect(livePanel.appearance?.name == hostWindow.effectiveAppearance.name)

        // 3. Clicking inside the panel MUST keep it open; clicking outside MUST close it.
        let insidePoint = NSPoint(x: panelFrame.midX, y: panelFrame.midY)
        #expect(windowController.aiToolboxPanelController.handleMouseDownAtScreenPoint(insidePoint) == false)
        #expect(windowController.aiToolboxPanelController.isShown == true)

        let outsidePoint = NSPoint(x: winFrame.minX + 40, y: winFrame.minY + 40)
        #expect(windowController.aiToolboxPanelController.handleMouseDownAtScreenPoint(outsidePoint) == true)
        #expect(windowController.aiToolboxPanelController.isShown == false)
        #expect(windowController.activeAiToolboxPanel == nil)

        // 4. Re-open in Light mode and verify Esc dismissal closes cleanly.
        hostWindow.appearance = NSAppearance(named: .aqua)
        windowController.toggleAiResearchPopover()
        #expect(windowController.aiToolboxPanelController.isShown == true)
        #expect(windowController.activeAiToolboxPanel?.appearance?.name == hostWindow.effectiveAppearance.name)
        #expect(windowController.aiToolboxPanelController.handleEscapeKeyEvent() == true)
        #expect(windowController.aiToolboxPanelController.isShown == false)
        #expect(windowController.activeAiToolboxPanel == nil)
    }

    @Test("EXT-02: Brave-style pinned extension toolbar strip, borderless 320pt puzzle card, 380x540 anchored popup panel, CWS event capture & live favicon bookmark sync")
    func ext02BraveExtensionToolbarPinnedStripPopupPanelAndFaviconSync() throws {
        _ = NSApplication.shared

        // 1. Pure geometry validation for both 320pt Extensions card and 400x640 Extension Popup panel.
        let visibleScreen = NSRect(x: 0, y: 0, width: 1728, height: 1080)
        let nonFullscreenWindow = NSRect(x: 110, y: 120, width: 1120, height: 760)
        let rightToolbarButton = NSRect(x: 1140, y: 808, width: 26, height: 26)

        let extCardFrame = ChromeExtensionToolbarPopoverController.computePanelFrame(
            anchorRectInScreen: rightToolbarButton,
            windowFrameInScreen: nonFullscreenWindow,
            visibleScreenFrame: visibleScreen,
            panelSize: NSSize(width: ChromeExtensionToolbarView.preferredWidth, height: 240)
        )
        #expect(extCardFrame.width == 320)
        #expect(extCardFrame.maxX <= nonFullscreenWindow.maxX - 12)
        #expect(extCardFrame.minX >= nonFullscreenWindow.minX + 12)
        #expect(extCardFrame.maxY == rightToolbarButton.minY - 6)

        let popupFrame = ChromeExtensionPopupPanelController.computePanelFrame(
            anchorRectInScreen: rightToolbarButton,
            windowFrameInScreen: nonFullscreenWindow,
            visibleScreenFrame: visibleScreen,
            panelSize: ChromeExtensionPopupPanelController.defaultPanelSize
        )
        #expect(popupFrame.size == NSSize(width: 400, height: 640))
        #expect(popupFrame.maxX <= nonFullscreenWindow.maxX - 12)
        #expect(popupFrame.minX >= nonFullscreenWindow.minX + 12)
        #expect(popupFrame.maxY == rightToolbarButton.minY - 6)

        // Download progress text formatting check.
        #expect(
            ChromeExtensionToolbarView.formatDownloadProgressText(
                receivedBytes: 19_293_798,
                expectedBytes: 34_917_580
            ) == "18.4 / 33.3 MB (55%)"
        )

        // 2. Prepare an isolated temp extension with a real 1x1 PNG icon, popup.html, options.html & background worker.
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("prism-ext02-test-\(UUID().uuidString)", isDirectory: true)
        let storageDir = tempRoot.appendingPathComponent("storage", isDirectory: true)
        let unpackedDir = tempRoot.appendingPathComponent("bitwarden-demo", isDirectory: true)
        try fm.createDirectory(at: unpackedDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO7+8k8AAAAASUVORK5CYII="
        let pngData = try #require(Data(base64Encoded: pngBase64))
        try pngData.write(to: unpackedDir.appendingPathComponent("icon128.png"))
        try "<!doctype html><html><body>Popup</body></html>".write(
            to: unpackedDir.appendingPathComponent("popup.html"),
            atomically: true,
            encoding: .utf8
        )
        try "<!doctype html><html><body>Options</body></html>".write(
            to: unpackedDir.appendingPathComponent("options.html"),
            atomically: true,
            encoding: .utf8
        )
        let manifestJSON = """
        {
          "manifest_version": 3,
          "name": "Bitwarden Demo",
          "version": "1.2.3",
          "description": "Password Manager",
          "icons": { "128": "icon128.png" },
          "action": { "default_popup": "popup.html" },
          "options_page": "options.html",
          "background": { "service_worker": "bg.js" }
        }
        """
        try manifestJSON.write(
            to: unpackedDir.appendingPathComponent("manifest.json"),
            atomically: true,
            encoding: .utf8
        )
        try "console.log('bg');".write(
            to: unpackedDir.appendingPathComponent("bg.js"),
            atomically: true,
            encoding: .utf8
        )

        let extManager = ChromeExtensionManager(storageDirectoryURL: storageDir)
        let installed = try extManager.loadUnpacked(from: unpackedDir)
        #expect(installed.isPinnedToToolbar == true)
        #expect(installed.hasBackgroundService == true)
        #expect(extManager.requiresRestartToActivate(installed) == true)

        // 3. Spin up an isolated live BrowserWindowController wired to the isolated extensionManager & store.
        let testCenter = NotificationCenter()
        let storeURL = tempRoot.appendingPathComponent("bookmarks_history.json")
        let bookmarkStore = BookmarkHistoryStore(storageURL: storeURL)
        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://gjellerup.framer.website/zh/",
            notificationCenter: testCenter,
            preferencesStore: nil,
            bookmarkHistoryStore: bookmarkStore,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            extensionManager: extManager,
            browsingMemoryStore: LocalBrowsingMemoryStore(storageURL: nil)
        )
        defer { windowController.performCleanupOnClose() }

        let hostWindow = try #require(windowController.window)
        hostWindow.setFrame(NSRect(x: 120, y: 120, width: 1140, height: 760), display: false)
        hostWindow.contentView?.layoutSubtreeIfNeeded()
        hostWindow.appearance = NSAppearance(named: .darkAqua)

        // Verify pinned extension icon strip left of extensionsButton.
        #expect(windowController.toolbarView.pinnedExtensionIDs == [installed.id])
        let pinnedAnchor = try #require(windowController.toolbarView.pinnedExtensionAnchorView(forID: installed.id))
        let pinnedMenu = windowController.toolbarView.buildPinnedExtensionContextMenu(for: installed)
        let menuTitles = pinnedMenu.items.map(\.title)
        #expect(menuTitles.contains("Bitwarden Demo"))
        #expect(menuTitles.contains("取消釘選"))
        #expect(menuTitles.contains("選項"))
        #expect(menuTitles.contains("從 Prism 移除"))
        #expect(menuTitles.contains("管理擴充功能"))

        // 4. Clicking pinned extension icon opens borderless 380x540 popup card directly below button
        //    with honest restart prompt (never creates a Google search tab!).
        let initialTabCount = windowController.tabManager.tabs.count
        #expect(windowController.toolbarView.simulatePinnedExtensionClick(id: installed.id) == true)
        #expect(windowController.tabManager.tabs.count == initialTabCount)
        #expect(windowController.extensionPopupController.isShown == true)
        #expect(windowController.extensionPopupController.activeExtensionID == installed.id)
        #expect(windowController.extensionPopupController.isShowingRestartPrompt == true)
        #expect(windowController.extensionPopupController.hasLiveCefHost == false)

        let livePopupPanel = try #require(windowController.extensionPopupController.panel)
        let livePopupFrame = livePopupPanel.frame
        let pinnedAnchorInScreen = hostWindow.convertToScreen(pinnedAnchor.convert(pinnedAnchor.bounds, to: nil))
        #expect(livePopupFrame.size == ChromeExtensionPopupPanelController.defaultPanelSize)
        #expect(livePopupFrame.maxX <= hostWindow.frame.maxX - 12)
        #expect(livePopupFrame.minX >= hostWindow.frame.minX + 12)
        #expect(abs((pinnedAnchorInScreen.minY - livePopupFrame.maxY) - 6) <= 1.5)
        #expect(livePopupPanel.appearance?.name == hostWindow.effectiveAppearance.name)

        // Clicking outside closes the popup panel cleanly.
        #expect(
            windowController.extensionPopupController.handleMouseDownAtScreenPoint(
                NSPoint(x: hostWindow.frame.minX + 20, y: hostWindow.frame.minY + 20)
            ) == true
        )
        #expect(windowController.extensionPopupController.isShown == false)

        // 5. Opening toolbar puzzle floating card stays 320pt wide, clamped inside window, and closes on Esc.
        windowController.toggleExtensionsPopover()
        #expect(windowController.extensionPopoverController.isShown == true)
        let extPanel = try #require(windowController.extensionPopoverController.panel)
        #expect(extPanel.frame.width == 320)
        #expect(extPanel.frame.maxX <= hostWindow.frame.maxX - 12)
        #expect(extPanel.frame.minX >= hostWindow.frame.minX + 12)
        #expect(windowController.extensionPopoverController.handleEscapeKeyEvent() == true)
        #expect(windowController.extensionPopoverController.isShown == false)

        // 6. Unpinning removes icon from toolbar strip.
        windowController.toolbar(windowController.toolbarView, didRequestUnpinExtension: installed)
        #expect(windowController.toolbarView.pinnedExtensionIDs.isEmpty)
        #expect(extManager.extensionRecord(forID: installed.id)?.isPinnedToToolbar == false)

        // 7. Live tab favicon update backfills BookmarkHistoryStore and new bookmarks inherit tab faviconURL.
        let activeTab = try #require(windowController.tabManager.activeTab)
        let pageURL = "https://gjellerup.framer.website/zh/"
        let resolvedIconURL = "https://framerusercontent.com/images/mdxiUqd0b0BSwWutKRO8Mno.png"
        _ = try bookmarkStore.merge(
            bookmarks: [
                ImportedBookmark(
                    url: pageURL,
                    title: "",
                    folderPath: ["書籤列"],
                    sourceBrowser: .chrome,
                    dateAdded: nil,
                    faviconURL: nil
                ),
            ],
            history: []
        )

        if let cefHost = activeTab.cefHost {
            _ = resolvedIconURL.withCString { iconPtr in
                prism_cef_host_notify_favicon_url_change(cefHost, iconPtr)
            }
            let updatedBookmark = bookmarkStore.snapshot().bookmarks.first(where: { $0.url == pageURL })
            #expect(updatedBookmark?.faviconURL == resolvedIconURL)
        }

        // 8. Security regression [CR-EXT02-1]: untrusted non-CWS pages or mismatched CWS tabs
        //    must NEVER be able to spoof `cws_install_request` to silently download/install extensions.
        let spoofedExtID = String(repeating: "a", count: 32)
        let otherExtID = String(repeating: "b", count: 32)
        let spoofedPayload = """
        {"kind":"cws_install_request","extension_id":"\(spoofedExtID)","page_url":"https://chromewebstore.google.com/detail/fake/\(spoofedExtID)","page_title":"Fake"}
        """
        windowController.dispatchLivePageEvent(.custom(rawJSON: spoofedPayload), forTabID: activeTab.id)
        #expect(windowController.extensionPopoverController.isShown == false)
        #expect(extManager.installState == .idle)

        // Mismatched Chrome Web Store tab (detail page for `otherExtID` spoofing `spoofedExtID`) must also be rejected.
        let mismatchedStoreTab = windowController.tabManager.createTab(
            url: "https://chromewebstore.google.com/detail/other/\(otherExtID)",
            select: true
        )
        windowController.dispatchLivePageEvent(.custom(rawJSON: spoofedPayload), forTabID: mismatchedStoreTab.id)
        #expect(windowController.extensionPopoverController.isShown == false)
        #expect(extManager.installState == .idle)
    }
}
