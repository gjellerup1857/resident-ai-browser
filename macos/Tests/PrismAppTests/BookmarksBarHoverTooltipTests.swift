import AppKit
import Foundation
import PrismAppCore
import Testing

@Suite("Bookmarks Bar Hover Tooltip Tests", .serialized)
@MainActor
struct BookmarksBarHoverTooltipTests {

    private func makeOfflineFaviconCache(notificationCenter: NotificationCenter) -> FaviconCache {
        FaviconCache(
            countLimit: 32,
            diskCacheDirectory: nil,
            notificationCenter: notificationCenter,
            fetcher: { _ in Data() },
            htmlHeadFetcher: { _ in Data() }
        )
    }

    private func makeHostWindow(
        frame: NSRect = NSRect(x: 100, y: 200, width: 1120, height: 680),
        appearanceName: NSAppearance.Name = .darkAqua
    ) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearanceName)
        return window
    }

    private func makeHostedBookmarksBar(
        width: CGFloat = 1080,
        bookmarks: [ImportedBookmark],
        customFolders: [[String]] = [],
        notificationCenter: NotificationCenter = NotificationCenter(),
        appearanceName: NSAppearance.Name = .darkAqua
    ) -> (window: NSWindow, barView: BookmarksBarView, notificationCenter: NotificationCenter) {
        let hostWindow = makeHostWindow(
            frame: NSRect(x: 100, y: 200, width: max(width, 400), height: 680),
            appearanceName: appearanceName
        )
        let cache = makeOfflineFaviconCache(notificationCenter: notificationCenter)
        let barView = BookmarksBarView(
            frame: NSRect(x: 0, y: 620, width: width, height: BookmarksBarView.expandedHeight),
            faviconCache: cache,
            notificationCenter: notificationCenter
        )
        barView.translatesAutoresizingMaskIntoConstraints = true
        barView.setBarVisible(true, animated: false)
        hostWindow.contentView?.addSubview(barView)
        barView.reloadBookmarks(bookmarks, customFolders: customFolders)
        barView.frame = NSRect(x: 0, y: 620, width: width, height: BookmarksBarView.expandedHeight)
        barView.layoutSubtreeIfNeeded()
        return (hostWindow, barView, notificationCenter)
    }

    private func makeEnterExitEvent(
        type: NSEvent.EventType,
        window: NSWindow
    ) throws -> NSEvent {
        try #require(
            NSEvent.enterExitEvent(
                with: type,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                trackingNumber: 1,
                userData: nil
            )
        )
    }

    private func collectButtons(in root: NSView) -> [NSButton] {
        var result: [NSButton] = []
        if let button = root as? NSButton {
            result.append(button)
        }
        for subview in root.subviews {
            result.append(contentsOf: collectButtons(in: subview))
        }
        return result
    }

    private func waitUntil(
        timeoutMilliseconds: Int = 500,
        condition: () -> Bool
    ) async throws -> Bool {
        let deadline = Date().addingTimeInterval(Double(timeoutMilliseconds) / 1000.0)
        while Date() < deadline {
            if condition() {
                return true
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private final class RecordingBookmarksDelegate: BookmarksBarViewDelegate {
        var selectedBookmarks: [ImportedBookmark] = []
        var importRequestCount = 0

        func bookmarksBarView(_ view: BookmarksBarView, didSelectBookmark bookmark: ImportedBookmark) {
            selectedBookmarks.append(bookmark)
        }

        func bookmarksBarViewDidRequestImport(_ view: BookmarksBarView) {
            importRequestCount += 1
        }
    }

    // MARK: - 1. Tooltip Content Resolution (Named + Blank Icon-Only + Accessibility ToolTip)

    @Test("hoverTooltipContent returns non-empty website title and full URL for named and blank-name icon-only bookmarks and preserves accessibility toolTip")
    func hoverTooltipContentForNamedAndIconOnlyBookmarks() throws {
        let namedBookmark = ImportedBookmark(
            url: "https://docs.swift.org/swift-book/",
            title: "The Swift Programming Language",
            folderPath: ["書籤列"],
            sourceBrowser: .brave,
            dateAdded: nil,
            isIconOnly: false
        )
        let iconOnlyBlankBookmark = ImportedBookmark(
            url: "https://github.com/apple/swift",
            title: "",
            folderPath: ["書籤列"],
            sourceBrowser: .brave,
            dateAdded: nil,
            isIconOnly: true
        )
        let iconOnlyWhitespaceInternalBookmark = ImportedBookmark(
            url: "prism://bookmarks",
            title: "   \n\t  ",
            folderPath: ["書籤列"],
            sourceBrowser: .brave,
            dateAdded: nil,
            isIconOnly: true
        )
        let multilineTitleBookmark = ImportedBookmark(
            url: "https://news.ycombinator.com/news",
            title: "Hacker\nNews\rFrontpage",
            folderPath: ["書籤列"],
            sourceBrowser: .chrome,
            dateAdded: nil,
            isIconOnly: false
        )

        let namedContent = BookmarksBarView.hoverTooltipContent(for: namedBookmark)
        #expect(namedContent.title == "The Swift Programming Language")
        #expect(namedContent.url == "https://docs.swift.org/swift-book/")

        let iconOnlyContent = BookmarksBarView.hoverTooltipContent(for: iconOnlyBlankBookmark)
        #expect(!iconOnlyContent.title.isEmpty)
        #expect(iconOnlyContent.title == "github.com")
        #expect(iconOnlyContent.url == "https://github.com/apple/swift")

        let internalContent = BookmarksBarView.hoverTooltipContent(for: iconOnlyWhitespaceInternalBookmark)
        #expect(internalContent.title == "書籤管理員")
        #expect(internalContent.url == "prism://bookmarks")

        let multilineContent = BookmarksBarView.hoverTooltipContent(for: multilineTitleBookmark)
        #expect(multilineContent.title == "Hacker News Frontpage")
        #expect(!multilineContent.title.contains("\n"))
        #expect(multilineContent.url == "https://news.ycombinator.com/news")

        let (hostWindow, barView, _) = makeHostedBookmarksBar(
            bookmarks: [namedBookmark, iconOnlyBlankBookmark]
        )
        defer {
            barView.dismissHoverTooltip()
            hostWindow.close()
        }

        let namedButton = try #require(barView.renderedBookmarkButton(forBookmarkURL: namedBookmark.url))
        #expect(namedButton.toolTip == "\(namedContent.title)\n\(namedContent.url)")

        let iconOnlyButton = try #require(barView.renderedBookmarkButton(forBookmarkURL: iconOnlyBlankBookmark.url))
        #expect(iconOnlyButton.toolTip == "\(iconOnlyContent.title)\n\(iconOnlyContent.url)")
    }

    // MARK: - 2. NSTrackingArea Uses .activeInActiveApp Across All Bar Buttons (CEF Focus Compatibility)

    @Test("BookmarksBarView buttons register NSTrackingArea with .activeInActiveApp rather than .activeInKeyWindow so hover works while Live CEF holds focus")
    func barButtonsUseActiveInActiveAppTrackingAreas() throws {
        var bookmarks: [ImportedBookmark] = [
            ImportedBookmark(
                url: "https://github.com",
                title: "",
                folderPath: ["書籤列"],
                sourceBrowser: .brave,
                dateAdded: nil,
                isIconOnly: true
            ),
            ImportedBookmark(
                url: "https://developer.apple.com",
                title: "Apple Developer",
                folderPath: ["書籤列"],
                sourceBrowser: .brave,
                dateAdded: nil,
                isIconOnly: false
            ),
            ImportedBookmark(
                url: "https://swift.org",
                title: "Swift",
                folderPath: ["書籤列", "開發文件"],
                sourceBrowser: .brave,
                dateAdded: nil,
                isIconOnly: false
            ),
        ]
        // Add extra items to force the right-side `»` overflow button to appear.
        for idx in 0..<12 {
            bookmarks.append(
                ImportedBookmark(
                    url: "https://example.com/item-\(idx)",
                    title: "Overflow Candidate Site \(idx)",
                    folderPath: ["書籤列"],
                    sourceBrowser: .brave,
                    dateAdded: nil,
                    isIconOnly: false
                )
            )
        }

        let (hostWindow, barView, _) = makeHostedBookmarksBar(width: 520, bookmarks: bookmarks)
        defer {
            barView.dismissHoverTooltip()
            hostWindow.close()
        }

        #expect(barView.isOverflowButtonVisible == true)

        let iconOnlyButton = try #require(barView.renderedBookmarkButton(forBookmarkURL: "https://github.com"))
        let namedButton = try #require(barView.renderedBookmarkButton(forBookmarkURL: "https://developer.apple.com"))

        let allPopulatedButtons = collectButtons(in: barView)
        #expect(allPopulatedButtons.contains(where: { $0 === iconOnlyButton }))
        #expect(allPopulatedButtons.contains(where: { $0 === namedButton }))
        #expect(allPopulatedButtons.contains(where: { $0.accessibilityIdentifier() == "prism.bookmarksBar.overflowButton" }))
        #expect(allPopulatedButtons.contains(where: { $0.accessibilityIdentifier().hasPrefix("prism.bookmarksBar.folder.") }))

        for button in allPopulatedButtons {
            button.updateTrackingAreas()
            let ownedAreas = button.trackingAreas.filter { $0.owner === button }
            #expect(!ownedAreas.isEmpty, "Button \(button.accessibilityIdentifier()) should register an owned NSTrackingArea")
            for area in ownedAreas {
                #expect(area.options.contains(.mouseEnteredAndExited))
                #expect(area.options.contains(.activeInActiveApp))
                #expect(!area.options.contains(.activeInKeyWindow))
            }
        }

        // Also verify empty-bar UnderlinedImportLinkButton uses `.activeInActiveApp`.
        let (emptyWindow, emptyBarView, _) = makeHostedBookmarksBar(width: 680, bookmarks: [])
        defer {
            emptyBarView.dismissHoverTooltip()
            emptyWindow.close()
        }

        let importButton = try #require(
            collectButtons(in: emptyBarView).first(where: { $0.accessibilityIdentifier() == "prism.bookmarksBar.importButton" })
        )
        importButton.updateTrackingAreas()
        let importOwnedAreas = importButton.trackingAreas.filter { $0.owner === importButton }
        #expect(!importOwnedAreas.isEmpty)
        for area in importOwnedAreas {
            #expect(area.options.contains(.activeInActiveApp))
            #expect(!area.options.contains(.activeInKeyWindow))
        }
    }

    // MARK: - 3. Non-Activating Floating NSPanel Properties, Long-URL Clamping & Screen Edge Bounds

    @Test("BookmarkHoverTooltipController builds a non-activating borderless NSPanel above CEF, truncates long tracking URLs, and clamps to screen bounds")
    func panelPropertiesTypographyLongURLAndScreenClamping() throws {
        #expect(BookmarkHoverTooltipController.defaultShowDelay == 0.28)

        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let tipSize = NSSize(width: 300, height: 46)

        // Normal anchor: placed directly below anchor aligned to leading edge.
        let normalAnchor = NSRect(x: 240, y: 760, width: 28, height: 24)
        let normalFrame = BookmarkHoverTooltipController.computeTooltipFrame(
            anchorRectInScreen: normalAnchor,
            tooltipSize: tipSize,
            visibleScreenFrame: screen
        )
        #expect(normalFrame.minX == 240)
        #expect(normalFrame.maxY == normalAnchor.minY - BookmarkHoverTooltipController.verticalGap)

        // Right-edge anchor: clamped inside visibleScreenFrame.maxX - screenEdgeMargin.
        let rightAnchor = NSRect(x: 1380, y: 760, width: 28, height: 24)
        let rightFrame = BookmarkHoverTooltipController.computeTooltipFrame(
            anchorRectInScreen: rightAnchor,
            tooltipSize: tipSize,
            visibleScreenFrame: screen
        )
        #expect(rightFrame.maxX <= screen.maxX - BookmarkHoverTooltipController.screenEdgeMargin)
        #expect(rightFrame.minX >= screen.minX + BookmarkHoverTooltipController.screenEdgeMargin)

        // Left-edge anchor: clamped inside visibleScreenFrame.minX + screenEdgeMargin.
        let leftAnchor = NSRect(x: -20, y: 760, width: 28, height: 24)
        let leftFrame = BookmarkHoverTooltipController.computeTooltipFrame(
            anchorRectInScreen: leftAnchor,
            tooltipSize: tipSize,
            visibleScreenFrame: screen
        )
        #expect(leftFrame.minX == screen.minX + BookmarkHoverTooltipController.screenEdgeMargin)

        // Bottom-edge anchor: flips directly above anchor instead of clipping off screen.
        let bottomAnchor = NSRect(x: 300, y: 12, width: 28, height: 24)
        let flippedFrame = BookmarkHoverTooltipController.computeTooltipFrame(
            anchorRectInScreen: bottomAnchor,
            tooltipSize: tipSize,
            visibleScreenFrame: screen
        )
        #expect(flippedFrame.minY == bottomAnchor.maxY + BookmarkHoverTooltipController.verticalGap)
        #expect(flippedFrame.maxY <= screen.maxY - BookmarkHoverTooltipController.screenEdgeMargin)

        // Verify live panel configuration & long tracking URL protection.
        let trackingQuery = String(repeating: "utm_campaign=very_long_tracker_segment_", count: 16)
        let longTrackingURL = "https://analytics.example.org/deep/path/report?\(trackingQuery)"
        let iconOnlyTrackingBookmark = ImportedBookmark(
            url: longTrackingURL,
            title: "",
            folderPath: ["書籤列"],
            sourceBrowser: .brave,
            dateAdded: nil,
            isIconOnly: true
        )

        let (hostWindow, barView, _) = makeHostedBookmarksBar(
            bookmarks: [iconOnlyTrackingBookmark],
            appearanceName: .darkAqua
        )
        defer {
            barView.dismissHoverTooltip()
            hostWindow.close()
        }

        let button = try #require(barView.renderedBookmarkButton(forBookmarkURL: longTrackingURL))
        barView.hoverTooltipController.showImmediately(for: iconOnlyTrackingBookmark, anchoredTo: button)

        #expect(barView.isHoverTooltipShown == true)
        #expect(barView.activeHoverTooltipContent?.title == "analytics.example.org")
        #expect(barView.activeHoverTooltipContent?.url == longTrackingURL)
        #expect(barView.hoverTooltipController.renderedTitleString == "analytics.example.org")
        #expect(barView.hoverTooltipController.renderedURLString == longTrackingURL)

        let panel = try #require(barView.hoverTooltipController.panel)
        #expect(panel.styleMask.contains(.borderless))
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.isReleasedWhenClosed == false)
        #expect(panel.animationBehavior == .none)
        #expect(panel.ignoresMouseEvents == true)
        #expect(panel.canBecomeKey == false)
        #expect(panel.canBecomeMain == false)
        #expect(panel.hidesOnDeactivate == true)
        #expect(panel.level == .popUpMenu)
        #expect(panel.appearance?.name == .darkAqua)

        let titleFont = try #require(barView.hoverTooltipController.titleFont)
        #expect(titleFont.pointSize == 12)
        #expect(NSFontManager.shared.traits(of: titleFont).contains(.boldFontMask))

        let urlFont = try #require(barView.hoverTooltipController.urlFont)
        #expect(urlFont.pointSize == 11)
        #expect(barView.hoverTooltipController.urlMaximumNumberOfLines == 1)

        #expect(barView.hoverTooltipController.currentFrame.width <= BookmarkHoverTooltipController.maxTooltipWidth)
        #expect(barView.hoverTooltipController.currentFrame.height < 64)
    }

    // MARK: - 4. Delayed Hover Presentation & Seamless Adjacent Bookmark Switching

    @Test("Hovering icon-only and adjacent bookmarks shows title and URL after delay and updates smoothly without panel recreation")
    func hoverDelayAndSeamlessAdjacentSwitching() async throws {
        let bookmarkA = ImportedBookmark(
            url: "https://github.com/project-prism",
            title: "",
            folderPath: ["書籤列"],
            sourceBrowser: .brave,
            dateAdded: nil,
            isIconOnly: true
        )
        let bookmarkB = ImportedBookmark(
            url: "https://developer.apple.com/documentation/appkit",
            title: "AppKit Documentation",
            folderPath: ["書籤列"],
            sourceBrowser: .brave,
            dateAdded: nil,
            isIconOnly: false
        )
        let bookmarkC = ImportedBookmark(
            url: "https://www.rust-lang.org/",
            title: "",
            folderPath: ["書籤列"],
            sourceBrowser: .brave,
            dateAdded: nil,
            isIconOnly: true
        )

        let (hostWindow, barView, _) = makeHostedBookmarksBar(
            bookmarks: [bookmarkA, bookmarkB, bookmarkC]
        )
        defer {
            barView.dismissHoverTooltip()
            hostWindow.close()
        }

        // Use a compact deterministic delay for fast test execution (default 0.28s verified above).
        barView.hoverTooltipController.showDelay = 0.03

        let buttonA = try #require(barView.renderedBookmarkButton(forBookmarkURL: bookmarkA.url))
        let buttonB = try #require(barView.renderedBookmarkButton(forBookmarkURL: bookmarkB.url))
        let buttonC = try #require(barView.renderedBookmarkButton(forBookmarkURL: bookmarkC.url))

        let enterEvent = try makeEnterExitEvent(type: .mouseEntered, window: hostWindow)
        let exitEvent = try makeEnterExitEvent(type: .mouseExited, window: hostWindow)

        // 1) Hover enters icon-only bookmark A: scheduled first, then shows title + URL after delay.
        buttonA.mouseEntered(with: enterEvent)
        #expect(barView.hoverTooltipController.isScheduled == true)
        #expect(barView.isHoverTooltipShown == false)

        let becameVisible = try await waitUntil(timeoutMilliseconds: 400) {
            barView.isHoverTooltipShown
        }
        #expect(becameVisible == true)
        #expect(barView.activeHoverTooltipContent?.title == "github.com")
        #expect(barView.activeHoverTooltipContent?.url == bookmarkA.url)

        let panelA = try #require(barView.hoverTooltipController.panel)
        let panelAIdentifier = ObjectIdentifier(panelA)
        let frameA = barView.hoverTooltipController.currentFrame

        // 2) Cursor glides across the 4pt gap from A -> B: exiting A hides immediately (no stuck bubble),
        //    and entering adjacent B within the handoff window updates immediately reusing the same panel.
        buttonA.mouseExited(with: exitEvent)
        #expect(barView.isHoverTooltipShown == false)

        buttonB.mouseEntered(with: enterEvent)
        #expect(barView.isHoverTooltipShown == true)
        #expect(barView.activeHoverTooltipContent?.title == "AppKit Documentation")
        #expect(barView.activeHoverTooltipContent?.url == bookmarkB.url)

        let panelB = try #require(barView.hoverTooltipController.panel)
        #expect(ObjectIdentifier(panelB) == panelAIdentifier)
        #expect(barView.hoverTooltipController.currentFrame.minX != frameA.minX)

        // 3) Out-of-order enter/exit (C entered before stale B exit): C stays shown and stale B exit is ignored.
        buttonC.mouseEntered(with: enterEvent)
        #expect(barView.isHoverTooltipShown == true)
        #expect(barView.activeHoverTooltipContent?.title == "www.rust-lang.org")
        #expect(barView.activeHoverTooltipContent?.url == bookmarkC.url)

        buttonB.mouseExited(with: exitEvent)
        #expect(barView.isHoverTooltipShown == true)
        #expect(barView.activeHoverTooltipContent?.title == "www.rust-lang.org")
        #expect(barView.activeHoverTooltipContent?.url == bookmarkC.url)
    }

    // MARK: - 5. Immediate Cancellation & Zero-Stale-Tooltip Cleanup Guarantees

    @Test("Hover tooltip cancels pending timer and dismisses immediately on mouse exit, click, bar hide, window close, deactivation, reload, and window detachment")
    func immediateCancellationAndDismissalWithoutResidualTooltip() async throws {
        let bookmark = ImportedBookmark(
            url: "https://example.com/prism",
            title: "Prism Portal",
            folderPath: ["書籤列"],
            sourceBrowser: .brave,
            dateAdded: nil,
            isIconOnly: false
        )

        let isolatedCenter = NotificationCenter()
        let (hostWindow, barView, _) = makeHostedBookmarksBar(
            bookmarks: [bookmark],
            notificationCenter: isolatedCenter
        )
        defer {
            barView.dismissHoverTooltip()
            hostWindow.close()
        }

        let delegate = RecordingBookmarksDelegate()
        barView.delegate = delegate
        barView.hoverTooltipController.showDelay = 0.05

        let button = try #require(barView.renderedBookmarkButton(forBookmarkURL: bookmark.url))
        let enterEvent = try makeEnterExitEvent(type: .mouseEntered, window: hostWindow)
        let exitEvent = try makeEnterExitEvent(type: .mouseExited, window: hostWindow)

        // 1) Exiting before delay elapses cancels timer and never pops up late.
        button.mouseEntered(with: enterEvent)
        #expect(barView.hoverTooltipController.isScheduled == true)
        button.mouseExited(with: exitEvent)
        #expect(barView.hoverTooltipController.isScheduled == false)
        #expect(barView.isHoverTooltipShown == false)

        try await Task.sleep(for: .milliseconds(90))
        #expect(barView.isHoverTooltipShown == false)

        // 2) Mouse exit after shown hides immediately.
        barView.hoverTooltipController.showImmediately(for: bookmark, anchoredTo: button)
        #expect(barView.isHoverTooltipShown == true)
        button.mouseExited(with: exitEvent)
        #expect(barView.isHoverTooltipShown == false)
        #expect(barView.activeHoverTooltipContent == nil)

        // 3) Clicking bookmark button dismisses immediately and triggers bookmark navigation.
        barView.hoverTooltipController.showImmediately(for: bookmark, anchoredTo: button)
        #expect(barView.isHoverTooltipShown == true)
        button.performClick(nil)
        #expect(barView.isHoverTooltipShown == false)
        #expect(delegate.selectedBookmarks.count == 1)

        // Programmatic click path also dismisses immediately.
        barView.hoverTooltipController.showImmediately(for: bookmark, anchoredTo: button)
        #expect(barView.isHoverTooltipShown == true)
        #expect(barView.simulateBookmarkClick(at: 0) == true)
        #expect(barView.isHoverTooltipShown == false)
        #expect(delegate.selectedBookmarks.count == 2)

        // 4) Hiding bookmarks bar dismisses immediately.
        barView.hoverTooltipController.showImmediately(for: bookmark, anchoredTo: button)
        #expect(barView.isHoverTooltipShown == true)
        barView.setBarVisible(false, animated: false)
        #expect(barView.isHoverTooltipShown == false)
        barView.setBarVisible(true, animated: false)

        // 5) Host window close and application resign-active notifications dismiss immediately.
        barView.hoverTooltipController.showImmediately(for: bookmark, anchoredTo: button)
        #expect(barView.isHoverTooltipShown == true)
        isolatedCenter.post(name: NSWindow.willCloseNotification, object: hostWindow)
        let hiddenOnClose = try await waitUntil(timeoutMilliseconds: 200) { !barView.isHoverTooltipShown }
        #expect(hiddenOnClose == true)

        barView.hoverTooltipController.showImmediately(for: bookmark, anchoredTo: button)
        #expect(barView.isHoverTooltipShown == true)
        isolatedCenter.post(name: NSApplication.didResignActiveNotification, object: nil)
        let hiddenOnDeactivate = try await waitUntil(timeoutMilliseconds: 200) { !barView.isHoverTooltipShown }
        #expect(hiddenOnDeactivate == true)

        // 6) Reloading bookmarks (rebuilding buttons) dismisses immediately.
        barView.hoverTooltipController.showImmediately(for: bookmark, anchoredTo: button)
        #expect(barView.isHoverTooltipShown == true)
        barView.reloadBookmarks([bookmark])
        #expect(barView.isHoverTooltipShown == false)

        // 7) Detaching BookmarksBarView from its host window dismisses immediately.
        let rebuiltButton = try #require(barView.renderedBookmarkButton(forBookmarkURL: bookmark.url))
        barView.hoverTooltipController.showImmediately(for: bookmark, anchoredTo: rebuiltButton)
        #expect(barView.isHoverTooltipShown == true)
        barView.removeFromSuperview()
        #expect(barView.isHoverTooltipShown == false)
    }
}
