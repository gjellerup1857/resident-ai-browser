import AppKit

@MainActor
public protocol BookmarksBarViewDelegate: AnyObject {
    func bookmarksBarView(_ view: BookmarksBarView, didSelectBookmark bookmark: ImportedBookmark)
    func bookmarksBarViewDidRequestImport(_ view: BookmarksBarView)
}

// MARK: - Hierarchical Bookmarks Tree Model

/// A single node in the native Bookmarks Bar tree: either a leaf bookmark or a nested folder.
public enum BookmarkBarNode: Equatable, Sendable {
    case bookmark(ImportedBookmark)
    case folder(BookmarkBarFolder)
}

/// A folder node containing ordered bookmarks and nested subfolders.
public struct BookmarkBarFolder: Equatable, Sendable {
    public let name: String
    public let path: [String]
    public var children: [BookmarkBarNode]

    public init(name: String, path: [String], children: [BookmarkBarNode] = []) {
        self.name = name
        self.path = path
        self.children = children
    }

    /// Recursively collects all leaf bookmarks contained in this folder and its descendants in display order.
    public var allBookmarks: [ImportedBookmark] {
        var result: [ImportedBookmark] = []
        for child in children {
            switch child {
            case .bookmark(let bm):
                result.append(bm)
            case .folder(let sub):
                result.append(contentsOf: sub.allBookmarks)
            }
        }
        return result
    }
}

/// Partitioned hierarchical representation derived from a flat ordered `[ImportedBookmark]` snapshot
/// plus optional explicit empty custom folders.
public struct BookmarkBarHierarchy: Equatable, Sendable {
    /// Top-level items belonging directly on the Bookmarks Bar (bookmarks + folders in original order).
    public let barNodes: [BookmarkBarNode]
    /// Non-bar root folders such as `Other Bookmarks` (`其他書籤`) and `Synced Bookmarks` (`行動版書籤`).
    public let otherRootFolders: [BookmarkBarFolder]

    public init(barNodes: [BookmarkBarNode] = [], otherRootFolders: [BookmarkBarFolder] = []) {
        self.barNodes = barNodes
        self.otherRootFolders = otherRootFolders
    }
}

/// Reconstructs Brave / Chrome / Safari / Arc folder trees from flat `[ImportedBookmark]` arrays
/// and custom folders while strictly preserving original sibling and folder ordering.
public enum BookmarkBarTreeBuilder: Sendable {
    public static let defaultBookmarksBarRootName = "書籤列"

    private static let bookmarksBarRootNames: Set<String> = [
        "bookmarks bar",
        "bookmark bar",
        "bookmarksbar",
        "書籤列",
        "书签栏",
        "favorites",
        "favorites bar",
        "我的最愛列",
    ]

    private static let otherBookmarksRootNames: Set<String> = [
        "other bookmarks",
        "other",
        "其他書籤",
        "其他书签",
        "synced bookmarks",
        "synced",
        "mobile bookmarks",
        "行動版書籤",
        "移动设备书签",
    ]

    /// Returns `true` when `folderName` corresponds to a browser's top-level Bookmarks Bar root.
    public static func isBookmarksBarRoot(_ folderName: String) -> Bool {
        bookmarksBarRootNames.contains(folderName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// Returns `true` when `folderName` corresponds to a browser's `Other Bookmarks` or `Synced/Mobile` root.
    public static func isOtherBookmarksRoot(_ folderName: String) -> Bool {
        otherBookmarksRootNames.contains(folderName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// Reconstructs the top-level `barNodes` and right-side `otherRootFolders` in exact input order.
    public static func build(from bookmarks: [ImportedBookmark]) -> BookmarkBarHierarchy {
        build(from: bookmarks, customFolders: [])
    }

    /// Reconstructs the top-level `barNodes` and right-side `otherRootFolders`, preserving explicitly
    /// created empty folders from `customFolders`.
    public static func build(
        from bookmarks: [ImportedBookmark],
        customFolders: [[String]]
    ) -> BookmarkBarHierarchy {
        var barNodes: [BookmarkBarNode] = []
        var otherRoots: [BookmarkBarFolder] = []

        for bookmark in bookmarks {
            let cleanedPath = bookmark.folderPath
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            guard let firstSegment = cleanedPath.first else {
                barNodes.append(.bookmark(bookmark))
                continue
            }

            if isBookmarksBarRoot(firstSegment) {
                let relativePath = Array(cleanedPath.dropFirst())
                insert(bookmark: bookmark, along: relativePath, basePath: [firstSegment], into: &barNodes)
            } else if isOtherBookmarksRoot(firstSegment) {
                let relativePath = Array(cleanedPath.dropFirst())
                if let existingIndex = otherRoots.firstIndex(where: { $0.name == firstSegment }) {
                    insert(
                        bookmark: bookmark,
                        along: relativePath,
                        basePath: [firstSegment],
                        into: &otherRoots[existingIndex].children
                    )
                } else {
                    var folder = BookmarkBarFolder(name: firstSegment, path: [firstSegment], children: [])
                    insert(
                        bookmark: bookmark,
                        along: relativePath,
                        basePath: [firstSegment],
                        into: &folder.children
                    )
                    otherRoots.append(folder)
                }
            } else {
                // Custom root folder (e.g., Arc Spaces or user-created folder) lives directly on the bar.
                insert(bookmark: bookmark, along: cleanedPath, basePath: [], into: &barNodes)
            }
        }

        for rawFolderPath in customFolders {
            let cleanedPath = rawFolderPath
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard let firstSegment = cleanedPath.first else { continue }

            if isBookmarksBarRoot(firstSegment) {
                let relativePath = Array(cleanedPath.dropFirst())
                guard !relativePath.isEmpty else { continue }
                ensureFolder(along: relativePath, basePath: [firstSegment], into: &barNodes)
            } else if isOtherBookmarksRoot(firstSegment) {
                let relativePath = Array(cleanedPath.dropFirst())
                if let existingIndex = otherRoots.firstIndex(where: { $0.name == firstSegment }) {
                    ensureFolder(
                        along: relativePath,
                        basePath: [firstSegment],
                        into: &otherRoots[existingIndex].children
                    )
                } else {
                    var folder = BookmarkBarFolder(name: firstSegment, path: [firstSegment], children: [])
                    ensureFolder(
                        along: relativePath,
                        basePath: [firstSegment],
                        into: &folder.children
                    )
                    otherRoots.append(folder)
                }
            } else {
                ensureFolder(along: cleanedPath, basePath: [], into: &barNodes)
            }
        }

        return BookmarkBarHierarchy(barNodes: barNodes, otherRootFolders: otherRoots)
    }

    private static func insert(
        bookmark: ImportedBookmark,
        along segments: [String],
        basePath: [String],
        into nodes: inout [BookmarkBarNode]
    ) {
        guard let head = segments.first else {
            nodes.append(.bookmark(bookmark))
            return
        }
        let tail = Array(segments.dropFirst())
        let folderPath = basePath + [head]

        if let existingIndex = nodes.firstIndex(where: { node in
            if case .folder(let folder) = node {
                return folder.name == head
            }
            return false
        }) {
            if case .folder(var existingFolder) = nodes[existingIndex] {
                insert(bookmark: bookmark, along: tail, basePath: folderPath, into: &existingFolder.children)
                nodes[existingIndex] = .folder(existingFolder)
            }
        } else {
            var newFolder = BookmarkBarFolder(name: head, path: folderPath, children: [])
            insert(bookmark: bookmark, along: tail, basePath: folderPath, into: &newFolder.children)
            nodes.append(.folder(newFolder))
        }
    }

    private static func ensureFolder(
        along segments: [String],
        basePath: [String],
        into nodes: inout [BookmarkBarNode]
    ) {
        guard let head = segments.first else { return }
        let tail = Array(segments.dropFirst())
        let folderPath = basePath + [head]

        if let existingIndex = nodes.firstIndex(where: { node in
            if case .folder(let folder) = node {
                return folder.name == head
            }
            return false
        }) {
            if case .folder(var existingFolder) = nodes[existingIndex] {
                ensureFolder(along: tail, basePath: folderPath, into: &existingFolder.children)
                nodes[existingIndex] = .folder(existingFolder)
            }
        } else {
            var newFolder = BookmarkBarFolder(name: head, path: folderPath, children: [])
            ensureFolder(along: tail, basePath: folderPath, into: &newFolder.children)
            nodes.append(.folder(newFolder))
        }
    }
}

// MARK: - BookmarksBarView

/// Pure native AppKit toggleable Bookmarks Bar (Layer 3: directly below UnifiedToolbarView,
/// toggled via `⌘⇧B`).
///
/// Features:
/// - Preserves exact Brave/Chrome `bookmark_bar` hierarchy: top-level bookmarks (including compact
///   icon-only bookmarks) and interactive folder buttons with recursive native `NSMenu` submenus.
/// - Full Brave 1:1 right-click context menus on bookmark buttons, folder buttons, and empty bar areas
///   (open in new tab/window/side panel/incognito, edit, cut/copy/paste, delete, add page/folder,
///   folder rename/delete, bookmark manager, bar display mode submenu, and "All Bookmarks" toggle).
/// - Renders real website favicons via `FaviconCache` (migrated Brave `Favicons` DB + async web cache).
/// - Cleanly moves items exceeding the bar width into a right-aligned `»` overflow menu without clipping,
///   and surfaces the trailing "所有書籤" button when enabled.
@MainActor
public final class BookmarksBarView: NSView {
    public static let expandedHeight: CGFloat = 30
    /// Compact width for blank-name (`isIconOnly == true`) Brave-proportioned icon-only bookmark pills.
    public static let compactIconOnlyButtonWidth: CGFloat = 28
    public static let bookmarkDragPasteboardType = NSPasteboard.PasteboardType("com.projectprism.bookmark-drag")

    private static let leadingEdgeInset: CGFloat = 12
    private static let quickAccessSize: CGFloat = 15
    private static let quickAccessSpacing: CGFloat = 10
    private static let itemSpacing: CGFloat = 4
    private static let pillHeight: CGFloat = 24
    private static let trailingEdgeInset: CGFloat = 10
    private static let overflowButtonWidth: CGFloat = 24
    private static let trailingDividerWidth: CGFloat = 1
    private static let trailingDividerSpacing: CGFloat = 8
    private static let fallbackLayoutWidth: CGFloat = 1200

    /// Process-wide bookmark clipboard shared across browser windows for Cut/Copy/Paste.
    private static var sharedClipboardBookmark: ImportedBookmark?

    public weak var delegate: BookmarksBarViewDelegate?
    public let faviconCache: FaviconCache
    public let notificationCenter: NotificationCenter
    /// Native Brave-style centered modal controller for editing/adding bookmarks and folders.
    public let editorModalController: BookmarkEditorModalController
    /// Native AppKit non-activating hover tooltip controller showing website title + URL above Live CEF.
    public let hoverTooltipController: BookmarkHoverTooltipController

    // MARK: - Optional Integration Callbacks (All Default `nil` for 100% Backwards Compatibility)

    public var onOpenURLInNewTab: ((String) -> Void)?
    public var onOpenURLInNewWindow: ((String) -> Void)?
    public var onOpenURLInSidePanel: ((String) -> Void)?
    public var onOpenURLInIncognitoWindow: ((String) -> Void)?
    public var onOpenBookmarkManager: (() -> Void)?
    public var onChangeBookmarksBarMode: ((BookmarksBarDisplayMode) -> Void)?
    public var onToggleAllBookmarksButton: ((Bool) -> Void)?
    public var currentBookmarksBarModeProvider: (() -> BookmarksBarDisplayMode)?
    public var isAllBookmarksButtonVisibleProvider: (() -> Bool)?
    public var onBookmarksDidMutate: (() -> Void)?

    /// Injectable pasteboard for isolated unit testing (defaults to `.general`).
    public var bookmarkPasteboard: NSPasteboard = .general

    /// Local fallback display mode when `currentBookmarksBarModeProvider` is not wired.
    public var currentBookmarksBarMode: BookmarksBarDisplayMode = .always

    /// Local toggle controlling visibility of the trailing "所有書籤" button when no external provider is set.
    public var isAllBookmarksButtonVisible: Bool = true {
        didSet {
            guard isAllBookmarksButtonVisible != oldValue else { return }
            layoutBarContents()
        }
    }

    private let quickAccessIconView = NSImageView()
    private let itemsContainerView = BookmarksBarContainerView()
    private let emptyPromptLabel = NSTextField(labelWithString: "為了快速存取，請將您的書籤置於書籤列上。")
    private let importButton = UnderlinedImportLinkButton()
    private let overflowButton = OverflowChevronButton()
    private let trailingSeparator = NSView()
    private var otherBookmarksButton: BookmarkFolderButton?
    private let bottomSeparator = NSView()
    private let dropIndicatorView = NSView()
    private var heightConstraint: NSLayoutConstraint?
    private var activeDropdownController: BookmarkDraggableDropdownController?
    private weak var highlightedDropFolderButton: BookmarkFolderButton?

    private weak var boundStore: BookmarkHistoryStore?
    private var lastSyncedStoreIdentity: UInt?
    private var lastSyncedBookmarksVersion: UInt64?
    private var localClipboardBookmark: ImportedBookmark?
    private var topLevelItemViews: [BookmarkBarControlView] = []
    private var barHierarchy = BookmarkBarHierarchy()
    private let faviconObserverBox = BookmarksBarFaviconObserverBox()

    public private(set) var bookmarks: [ImportedBookmark] = []
    public private(set) var customFolders: [[String]] = []
    public private(set) var isBarVisible: Bool = false
    /// Top-level `bookmark_bar` nodes (bookmarks and folders) in display order.
    public private(set) var topLevelBarNodes: [BookmarkBarNode] = []
    /// Non-bar root folders (`Other Bookmarks`, `Synced Bookmarks`, etc.).
    public private(set) var otherRootFolders: [BookmarkBarFolder] = []
    /// Top-level nodes currently placed into the right-side `»` overflow menu.
    public private(set) var overflowNodes: [BookmarkBarNode] = []
    /// Non-bar root folders folded into the `»` overflow menu when horizontal width is very tight.
    public private(set) var overflowOtherFolders: [BookmarkBarFolder] = []

    /// Total number of stored bookmarks loaded into this bar (preserved for backwards compatibility).
    public var renderedBookmarkCount: Int {
        bookmarks.count
    }

    /// Number of top-level buttons currently visible inline on the bar (excluding overflow).
    public var visibleTopLevelItemCount: Int {
        max(0, topLevelBarNodes.count - overflowNodes.count)
    }

    /// Whether the right-side `»` overflow button is currently visible.
    public var isOverflowButtonVisible: Bool {
        !overflowButton.isHidden
    }

    /// Whether the right-side "所有書籤" button is currently visible inline on the bar.
    public var isTrailingAllBookmarksButtonDisplayed: Bool {
        guard let btn = otherBookmarksButton else { return false }
        return !btn.isHidden
    }

    /// Names of top-level folders present on the Bookmarks Bar in display order.
    public var topLevelFolderNames: [String] {
        topLevelBarNodes.compactMap { node in
            if case .folder(let folder) = node {
                return folder.name
            }
            return nil
        }
    }

    /// Whether the native AppKit bookmark hover tooltip bubble is currently visible.
    public var isHoverTooltipShown: Bool {
        hoverTooltipController.isShown
    }

    /// Currently displayed hover tooltip content (`title`, `url`), or `nil` when hidden.
    public var activeHoverTooltipContent: (title: String, url: String)? {
        guard hoverTooltipController.isShown,
              let title = hoverTooltipController.currentTitle,
              let url = hoverTooltipController.currentURL
        else {
            return nil
        }
        return (title: title, url: url)
    }

    /// Resolves the two-line hover tooltip content (`title` and `url`) for any bookmark,
    /// guaranteeing a non-empty website title or domain even for blank-name (`isIconOnly`) bookmarks.
    public nonisolated static func hoverTooltipContent(for bookmark: ImportedBookmark) -> (title: String, url: String) {
        let sanitizedURL = bookmark.url
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTitle = resolvedDisplayTitle(for: bookmark)
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = rawTitle.isEmpty ? (sanitizedURL.isEmpty ? "書籤" : sanitizedURL) : rawTitle
        return (title: resolvedTitle, url: sanitizedURL)
    }

    public init(
        frame frameRect: NSRect = .zero,
        faviconCache: FaviconCache = .shared,
        notificationCenter: NotificationCenter = .default
    ) {
        self.faviconCache = faviconCache
        self.notificationCenter = notificationCenter
        self.editorModalController = BookmarkEditorModalController(notificationCenter: notificationCenter)
        self.hoverTooltipController = BookmarkHoverTooltipController(notificationCenter: notificationCenter)
        super.init(frame: frameRect)
        setupHierarchy()
        applyVisibility(false, animated: false)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setupHierarchy() {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        quickAccessIconView.image = NSImage(
            systemSymbolName: "square.grid.2x2",
            accessibilityDescription: "書籤快速存取"
        )?.withSymbolConfiguration(.init(pointSize: 13.5, weight: .regular))
        quickAccessIconView.imageScaling = .scaleProportionallyDown
        quickAccessIconView.contentTintColor = BookmarksBarPalette.secondaryIcon
        quickAccessIconView.toolTip = "書籤列"
        quickAccessIconView.translatesAutoresizingMaskIntoConstraints = false
        quickAccessIconView.setAccessibilityIdentifier("prism.bookmarksBar.quickAccessIcon")

        itemsContainerView.wantsLayer = true
        itemsContainerView.translatesAutoresizingMaskIntoConstraints = false
        itemsContainerView.contextMenuProvider = { [weak self] in
            self?.buildEmptyAreaContextMenu() ?? NSMenu()
        }
        itemsContainerView.dragTargetDelegate = self

        dropIndicatorView.wantsLayer = true
        dropIndicatorView.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        dropIndicatorView.layer?.cornerRadius = 1
        dropIndicatorView.isHidden = true
        dropIndicatorView.translatesAutoresizingMaskIntoConstraints = true
        itemsContainerView.addSubview(dropIndicatorView)

        registerForDraggedTypes([Self.bookmarkDragPasteboardType, .URL, .string])

        emptyPromptLabel.font = .systemFont(ofSize: 12, weight: .regular)
        emptyPromptLabel.textColor = BookmarksBarPalette.promptText
        emptyPromptLabel.translatesAutoresizingMaskIntoConstraints = true

        importButton.configure(
            label: "匯入書籤…",
            target: self,
            action: #selector(handleImportClicked)
        )
        importButton.translatesAutoresizingMaskIntoConstraints = true
        importButton.setAccessibilityIdentifier("prism.bookmarksBar.importButton")

        overflowButton.configure(target: self, action: #selector(handleOverflowButtonClicked(_:)))
        overflowButton.isHidden = true
        overflowButton.translatesAutoresizingMaskIntoConstraints = true
        overflowButton.setAccessibilityIdentifier("prism.bookmarksBar.overflowButton")

        trailingSeparator.wantsLayer = true
        trailingSeparator.isHidden = true
        trailingSeparator.translatesAutoresizingMaskIntoConstraints = true

        bottomSeparator.wantsLayer = true
        bottomSeparator.translatesAutoresizingMaskIntoConstraints = false

        addSubview(quickAccessIconView)
        addSubview(itemsContainerView)
        addSubview(overflowButton)
        addSubview(trailingSeparator)
        addSubview(bottomSeparator)

        let height = heightAnchor.constraint(equalToConstant: 0)
        heightConstraint = height

        NSLayoutConstraint.activate([
            height,

            quickAccessIconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.leadingEdgeInset),
            quickAccessIconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            quickAccessIconView.widthAnchor.constraint(equalToConstant: Self.quickAccessSize),
            quickAccessIconView.heightAnchor.constraint(equalToConstant: Self.quickAccessSize),

            itemsContainerView.leadingAnchor.constraint(
                equalTo: quickAccessIconView.trailingAnchor,
                constant: Self.quickAccessSpacing
            ),
            itemsContainerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            itemsContainerView.topAnchor.constraint(equalTo: topAnchor),
            itemsContainerView.bottomAnchor.constraint(equalTo: bottomSeparator.topAnchor),

            bottomSeparator.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomSeparator.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomSeparator.bottomAnchor.constraint(equalTo: bottomAnchor),
            bottomSeparator.heightAnchor.constraint(equalToConstant: 1),
        ])

        setAccessibilityIdentifier("prism.bookmarksBar")
        installFaviconUpdateObserver()
        applyAppearanceColors()
        rebuildItems()
    }

    private func installFaviconUpdateObserver() {
        faviconObserverBox.removeAll()
        var centers: [NotificationCenter] = [faviconCache.notificationCenter]
        if notificationCenter !== faviconCache.notificationCenter {
            centers.append(notificationCenter)
        }
        for center in centers {
            let token = center.addObserver(
                forName: .prismFaviconDidUpdate,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let pageURL = notification.userInfo?[FaviconCache.pageURLUserInfoKey] as? String
                let host = notification.userInfo?[FaviconCache.hostUserInfoKey] as? String
                let iconURL = notification.userInfo?[FaviconCache.iconURLUserInfoKey] as? String
                MainActor.assumeIsolated {
                    self?.handleFaviconDidUpdate(pageURL: pageURL, host: host, iconURL: iconURL)
                }
            }
            faviconObserverBox.add(token: token, center: center)
        }
    }

    private func handleFaviconDidUpdate(pageURL: String?, host: String?, iconURL: String?) {
        let updatedPageKey = pageURL.map { MigrationURLSanitizer.normalizedKey(for: $0) }
        let updatedHost = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            ?? pageURL.flatMap { URL(string: $0)?.host?.lowercased() }
        var layoutDirty = false

        for view in topLevelItemViews {
            guard let itemButton = view as? BookmarkItemButton else { continue }
            let bmKey = MigrationURLSanitizer.normalizedKey(for: itemButton.bookmark.url)
            let bmHost = URL(string: itemButton.bookmark.url)?.host?.lowercased()
            let matchesPage = (updatedPageKey != nil && bmKey == updatedPageKey)
            let matchesHost = (updatedHost != nil && bmHost == updatedHost)
            guard matchesPage || matchesHost else { continue }

            let widthBefore = itemButton.preferredWidth
            itemButton.refreshFaviconIfAvailable(
                from: faviconCache,
                explicitIconURLOverride: iconURL
            )
            if itemButton.preferredWidth != widthBefore {
                layoutDirty = true
            }
        }

        if layoutDirty {
            layoutBarContents()
        }
    }

    /// Inspectable preferred width for a rendered top-level bookmark button matching `url` (used in unit tests).
    public func renderedButtonPreferredWidth(forBookmarkURL url: String) -> CGFloat? {
        let key = MigrationURLSanitizer.normalizedKey(for: url)
        for view in topLevelItemViews {
            if let button = view as? BookmarkItemButton,
               MigrationURLSanitizer.normalizedKey(for: button.bookmark.url) == key
            {
                return button.preferredWidth
            }
        }
        return nil
    }

    /// Returns whether the rendered top-level bookmark button matching `url` currently displays a real website favicon.
    public func renderedButtonHasRealFavicon(forBookmarkURL url: String) -> Bool {
        let key = MigrationURLSanitizer.normalizedKey(for: url)
        for view in topLevelItemViews {
            if let button = view as? BookmarkItemButton,
               MigrationURLSanitizer.normalizedKey(for: button.bookmark.url) == key
            {
                return button.hasRealFavicon
            }
        }
        return false
    }

    /// Returns the rendered top-level bookmark `NSButton` matching `url` (for accessibility/tooltip verification).
    public func renderedBookmarkButton(forBookmarkURL url: String) -> NSButton? {
        let key = MigrationURLSanitizer.normalizedKey(for: url)
        for view in topLevelItemViews {
            if let button = view as? BookmarkItemButton,
               MigrationURLSanitizer.normalizedKey(for: button.bookmark.url) == key
            {
                return button
            }
        }
        return nil
    }

    /// Immediately cancels any pending timer and hides the native bookmark hover tooltip.
    public func dismissHoverTooltip() {
        hoverTooltipController.hide()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearanceColors()
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            hoverTooltipController.hide()
            editorModalController.close()
            dismissActiveDropdown()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public func dismissActiveDropdown() {
        activeDropdownController?.close()
        activeDropdownController = nil
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyAppearanceColors()
        layoutBarContents()
    }

    public override func layout() {
        super.layout()
        layoutBarContents()
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        buildEmptyAreaContextMenu()
    }

    public override func rightMouseDown(with event: NSEvent) {
        hoverTooltipController.hide()
        let menu = buildEmptyAreaContextMenu()
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    public override func mouseDown(with event: NSEvent) {
        hoverTooltipController.hide()
        if event.modifierFlags.contains(.control) {
            let menu = buildEmptyAreaContextMenu()
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        super.mouseDown(with: event)
    }

    /// Shows or hides the Bookmarks Bar (`⌘⇧B`).
    public func setBarVisible(_ visible: Bool, animated: Bool = false) {
        applyVisibility(visible, animated: animated)
    }

    private func applyVisibility(_ visible: Bool, animated: Bool) {
        isBarVisible = visible
        if !visible {
            hoverTooltipController.hide()
        }
        let targetHeight: CGFloat = visible ? Self.expandedHeight : 0
        if visible {
            isHidden = false
        }

        let update: @MainActor () -> Void = {
            self.heightConstraint?.constant = targetHeight
            self.alphaValue = visible ? 1.0 : 0.0
        }

        if animated && (window?.isVisible == true) {
            PrismMotion.animate(duration: PrismMotion.fastDuration, changes: update) {
                if !self.isBarVisible {
                    self.isHidden = true
                }
            }
        } else {
            update()
            isHidden = !visible
        }
    }

    /// Refreshes displayed bookmarks and custom folders directly from a `BookmarkHistoryStore`
    /// and mounts its migrated `favicons/` disk cache directory for instant offline website icons.
    public func refresh(from store: BookmarkHistoryStore) {
        boundStore = store
        faviconCache.registerDiskCacheDirectory(store.faviconsDirectoryURL)
        let snap = store.bookmarksBarSnapshot()
        lastSyncedStoreIdentity = store.storeIdentity
        lastSyncedBookmarksVersion = snap.version
        reloadBookmarks(snap.bookmarks, customFolders: snap.customFolders)
    }

    /// O(1) version-checked refresh: skips rebuilding all bookmark buttons when neither the backing
    /// store identity nor its `bookmarksVersion` has changed (eliminates UI hot-path view churn).
    public func refreshIfNeeded(from store: BookmarkHistoryStore) {
        let storeID = store.storeIdentity
        let currentVersion = store.bookmarksVersion
        if boundStore === store,
           lastSyncedStoreIdentity == storeID,
           lastSyncedBookmarksVersion == currentVersion
        {
            return
        }
        refresh(from: store)
    }

    /// Replaces rendered bookmark items and rebuilds the folder tree cleanly without leaking old subviews.
    public func reloadBookmarks(_ items: [ImportedBookmark]) {
        reloadBookmarks(items, customFolders: customFolders)
    }

    /// Replaces rendered bookmark items and explicit custom folders, rebuilding the folder tree cleanly.
    public func reloadBookmarks(_ items: [ImportedBookmark], customFolders: [[String]]) {
        bookmarks = items
        self.customFolders = customFolders
        barHierarchy = BookmarkBarTreeBuilder.build(from: items, customFolders: customFolders)
        topLevelBarNodes = barHierarchy.barNodes
        otherRootFolders = barHierarchy.otherRootFolders
        rebuildItems()
    }

    /// Directly testable trigger simulating a user clicking the bookmark at `index` in `bookmarks`.
    @discardableResult
    public func simulateBookmarkClick(at index: Int) -> Bool {
        guard bookmarks.indices.contains(index) else { return false }
        hoverTooltipController.hide()
        delegate?.bookmarksBarView(self, didSelectBookmark: bookmarks[index])
        return true
    }

    /// Builds a native recursive `NSMenu` for any folder node (used both interactively and in unit tests).
    public func buildMenu(for folder: BookmarkBarFolder) -> NSMenu {
        buildMenu(for: folder.children, trailingFolders: [])
    }

    /// Builds the native `NSMenu` presented by the right-side `»` overflow button.
    public func buildOverflowMenu() -> NSMenu {
        buildMenu(for: overflowNodes, trailingFolders: overflowOtherFolders)
    }

    /// Test helper simulating selection of a menu item constructed by `buildMenu(for:)` or `buildOverflowMenu()`.
    @discardableResult
    public func simulateSelectMenuItem(_ item: NSMenuItem) -> Bool {
        guard let bookmark = item.representedObject as? ImportedBookmark else {
            return false
        }
        delegate?.bookmarksBarView(self, didSelectBookmark: bookmark)
        return true
    }

    /// Test helper directly invoking any enabled context menu item produced by
    /// `buildBookmarkContextMenu(for:)`, `buildFolderContextMenu(for:)`, or `buildEmptyAreaContextMenu()`.
    @discardableResult
    public func simulateContextMenuItem(_ item: NSMenuItem) -> Bool {
        guard item.isEnabled, let action = item.action, let target = item.target else {
            return false
        }
        return NSApplication.shared.sendAction(action, to: target, from: item)
    }

    /// Updates visibility of the trailing "所有書籤" button and immediately re-lays out bar items.
    public func setAllBookmarksButtonVisible(_ visible: Bool) {
        isAllBookmarksButtonVisible = visible
        layoutBarContents()
    }

    /// Refreshes localized labels on the Bookmarks Bar (e.g. after switching UI language).
    public func refreshLocalizedLabels() {
        rebuildItems()
    }

    // MARK: - Brave 1:1 Right-Click Context Menus (Public for Deterministic Testing)

    /// Builds the Brave 1:1 right-click context menu for an individual bookmark item.
    public func buildBookmarkContextMenu(for bookmark: ImportedBookmark) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let payload = BookmarkContextPayload(bookmark: bookmark)

        // Group 1: Open targets
        menu.addItem(makeContextItem(
            title: barText(.openInNewTab),
            action: #selector(handleContextOpenInNewTab(_:)),
            payload: payload
        ))
        menu.addItem(makeContextItem(
            title: barText(.openInNewWindow),
            action: #selector(handleContextOpenInNewWindow(_:)),
            payload: payload
        ))
        menu.addItem(makeContextItem(
            title: barText(.openInSidePanel),
            action: #selector(handleContextOpenInSidePanel(_:)),
            payload: payload
        ))
        menu.addItem(makeContextItem(
            title: barText(.openInIncognitoWindow),
            action: #selector(handleContextOpenInIncognitoWindow(_:)),
            payload: payload
        ))

        menu.addItem(.separator())

        // Group 2: Edit
        menu.addItem(makeContextItem(
            title: barText(.editEllipsis),
            action: #selector(handleContextEditBookmark(_:)),
            payload: payload
        ))

        menu.addItem(.separator())

        // Group 3: Cut / Copy / Paste
        menu.addItem(makeContextItem(
            title: barText(.cut),
            action: #selector(handleContextCutBookmark(_:)),
            payload: payload
        ))
        menu.addItem(makeContextItem(
            title: barText(.copy),
            action: #selector(handleContextCopyBookmark(_:)),
            payload: payload
        ))
        let pasteItem = makeContextItem(
            title: barText(.paste),
            action: #selector(handleContextPasteBookmark(_:)),
            payload: BookmarkContextPayload(folderPath: targetFolderPath(for: bookmark))
        )
        pasteItem.isEnabled = canPasteBookmark()
        menu.addItem(pasteItem)

        menu.addItem(.separator())

        // Group 4: Delete
        menu.addItem(makeContextItem(
            title: barText(.delete),
            action: #selector(handleContextDeleteBookmark(_:)),
            payload: payload
        ))

        menu.addItem(.separator())

        // Group 5: Add Page / Add Folder
        let addPayload = BookmarkContextPayload(folderPath: targetFolderPath(for: bookmark))
        menu.addItem(makeContextItem(
            title: barText(.addPageEllipsis),
            action: #selector(handleContextAddPage(_:)),
            payload: addPayload
        ))
        menu.addItem(makeContextItem(
            title: barText(.addFolderEllipsis),
            action: #selector(handleContextAddFolder(_:)),
            payload: addPayload
        ))

        menu.addItem(.separator())

        // Group 6: Manager & Bar Visibility Controls
        appendSharedBarManagementItems(to: menu)
        return menu
    }

    /// Builds the Brave 1:1 right-click context menu for a folder button on the Bookmarks Bar.
    public func buildFolderContextMenu(for folder: BookmarkBarFolder) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let folderPayload = BookmarkContextPayload(folder: folder)
        let folderPathPayload = BookmarkContextPayload(folderPath: folder.path)
        let allLeafBookmarks = folder.allBookmarks

        let openAllTitle = allLeafBookmarks.isEmpty
            ? barText(.openAllInNewTabs)
            : "\(barText(.openAllInNewTabs)) (\(allLeafBookmarks.count))"
        let openAllItem = makeContextItem(
            title: openAllTitle,
            action: #selector(handleContextOpenAllInNewTabs(_:)),
            payload: folderPayload
        )
        openAllItem.isEnabled = !allLeafBookmarks.isEmpty
        menu.addItem(openAllItem)

        menu.addItem(.separator())

        menu.addItem(makeContextItem(
            title: barText(.renameEllipsis),
            action: #selector(handleContextRenameFolder(_:)),
            payload: folderPayload
        ))
        menu.addItem(makeContextItem(
            title: barText(.deleteFolder),
            action: #selector(handleContextDeleteFolder(_:)),
            payload: folderPayload
        ))

        menu.addItem(.separator())

        menu.addItem(makeContextItem(
            title: barText(.addPageEllipsis),
            action: #selector(handleContextAddPage(_:)),
            payload: folderPathPayload
        ))
        menu.addItem(makeContextItem(
            title: barText(.addFolderEllipsis),
            action: #selector(handleContextAddFolder(_:)),
            payload: folderPathPayload
        ))
        let pasteItem = makeContextItem(
            title: barText(.paste),
            action: #selector(handleContextPasteBookmark(_:)),
            payload: folderPathPayload
        )
        pasteItem.isEnabled = canPasteBookmark()
        menu.addItem(pasteItem)

        menu.addItem(.separator())

        appendSharedBarManagementItems(to: menu)
        return menu
    }

    /// Builds the right-click context menu for empty space on the Bookmarks Bar.
    public func buildEmptyAreaContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let barRootPayload = BookmarkContextPayload(folderPath: defaultTopLevelFolderPath())

        let pasteItem = makeContextItem(
            title: barText(.paste),
            action: #selector(handleContextPasteBookmark(_:)),
            payload: barRootPayload
        )
        pasteItem.isEnabled = canPasteBookmark()
        menu.addItem(pasteItem)

        menu.addItem(.separator())

        menu.addItem(makeContextItem(
            title: barText(.addPageEllipsis),
            action: #selector(handleContextAddPage(_:)),
            payload: barRootPayload
        ))
        menu.addItem(makeContextItem(
            title: barText(.addFolderEllipsis),
            action: #selector(handleContextAddFolder(_:)),
            payload: barRootPayload
        ))

        menu.addItem(.separator())

        appendSharedBarManagementItems(to: menu)
        return menu
    }

    private func appendSharedBarManagementItems(to menu: NSMenu) {
        menu.addItem(makeContextItem(
            title: barText(.openBookmarkManager),
            action: #selector(handleContextOpenBookmarkManager(_:)),
            payload: nil
        ))

        let showBarItem = NSMenuItem(title: barText(.showBookmarksBar), action: nil, keyEquivalent: "")
        showBarItem.isEnabled = true
        showBarItem.submenu = buildBookmarksBarDisplayModeSubmenu()
        menu.addItem(showBarItem)

        let allBookmarksToggleItem = makeContextItem(
            title: barText(.showAllBookmarksButton),
            action: #selector(handleContextToggleAllBookmarksButton(_:)),
            payload: nil
        )
        allBookmarksToggleItem.state = effectiveAllBookmarksButtonVisible ? .on : .off
        menu.addItem(allBookmarksToggleItem)
    }

    private func buildBookmarksBarDisplayModeSubmenu() -> NSMenu {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let activeMode = effectiveBookmarksBarDisplayMode

        let options: [(BookmarksBarDisplayMode, BarContextStringKey)] = [
            (.always, .modeAlways),
            (.newTabOnly, .modeNewTabOnly),
            (.never, .modeNever),
        ]
        for (mode, titleKey) in options {
            let item = makeContextItem(
                title: barText(titleKey),
                action: #selector(handleContextSelectBookmarksBarMode(_:)),
                payload: BookmarkContextPayload(displayMode: mode)
            )
            item.state = (activeMode == mode) ? .on : .off
            submenu.addItem(item)
        }
        return submenu
    }

    private func makeContextItem(
        title: String,
        action: Selector,
        payload: BookmarkContextPayload?
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = payload
        item.isEnabled = true
        return item
    }

    // MARK: - Programmatic Bookmark & Folder Operations (Used by Context Menu & Unit Tests)

    /// Returns whether a valid bookmark or sanitized `http`/`https` URL is currently available to paste.
    public func canPasteBookmark() -> Bool {
        resolveClipboardBookmarkForPaste() != nil
    }

    /// Copies a bookmark into the bookmark clipboard and system pasteboard.
    public func performCopyBookmark(_ bookmark: ImportedBookmark) {
        setClipboardBookmark(bookmark)
        bookmarkPasteboard.clearContents()
        bookmarkPasteboard.setString(bookmark.url, forType: .string)
    }

    /// Cuts a bookmark (copies to clipboard, deletes from `BookmarkHistoryStore`, and refreshes the bar).
    @discardableResult
    public func performCutBookmark(_ bookmark: ImportedBookmark) -> Bool {
        performCopyBookmark(bookmark)
        return performDeleteBookmark(bookmark)
    }

    /// Pastes the clipboard bookmark or URL into `folderPath`, persists, and refreshes immediately.
    @discardableResult
    public func performPasteBookmark(intoFolderPath folderPath: [String]) -> ImportedBookmark? {
        guard let candidate = resolveClipboardBookmarkForPaste() else {
            return nil
        }
        let targetPath = folderPath.isEmpty ? defaultTopLevelFolderPath() : folderPath
        if let store = boundStore {
            let saved = try? store.addBookmark(
                url: candidate.url,
                title: candidate.title,
                folderPath: targetPath,
                sourceBrowser: candidate.sourceBrowser,
                faviconURL: candidate.faviconURL,
                isIconOnly: candidate.isIconOnly
            )
            if saved != nil {
                notifyStoreMutated(store)
            }
            return saved
        }

        let pasted = ImportedBookmark(
            url: candidate.url,
            title: candidate.title,
            folderPath: targetPath,
            sourceBrowser: candidate.sourceBrowser,
            dateAdded: Date(),
            faviconURL: candidate.faviconURL,
            isIconOnly: candidate.isIconOnly
        )
        var next = bookmarks
        let key = MigrationURLSanitizer.normalizedKey(for: pasted.url)
        if let idx = next.firstIndex(where: { MigrationURLSanitizer.normalizedKey(for: $0.url) == key }) {
            next[idx] = pasted
        } else {
            next.append(pasted)
        }
        reloadBookmarks(next, customFolders: customFolders)
        onBookmarksDidMutate?()
        return pasted
    }

    /// Updates a bookmark's title, URL, and folder path (leaving `newTitle` blank preserves compact icon-only mode).
    @discardableResult
    public func performEditBookmark(
        _ bookmark: ImportedBookmark,
        newTitle: String,
        newURL: String,
        newFolderPath: [String]
    ) -> ImportedBookmark? {
        guard let normalizedURL = Self.normalizeBookmarkInputURL(newURL) else {
            return nil
        }
        let cleanedTitle = newTitle
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let isIconOnly = cleanedTitle.isEmpty
        let resolvedFolderPath = newFolderPath.isEmpty ? defaultTopLevelFolderPath() : newFolderPath

        if let store = boundStore {
            let updated = try? store.updateBookmark(
                originalURL: bookmark.url,
                newTitle: cleanedTitle,
                newURL: normalizedURL,
                newFolderPath: resolvedFolderPath,
                isIconOnly: isIconOnly
            )
            if updated != nil {
                notifyStoreMutated(store)
            }
            return updated
        }

        let fallbackTitle = cleanedTitle.isEmpty
            ? MigrationURLSanitizer.cleanTitle(nil, fallbackURL: normalizedURL)
            : cleanedTitle
        let updated = ImportedBookmark(
            url: normalizedURL,
            title: fallbackTitle,
            folderPath: resolvedFolderPath,
            sourceBrowser: bookmark.sourceBrowser,
            dateAdded: bookmark.dateAdded,
            faviconURL: bookmark.faviconURL,
            isIconOnly: isIconOnly
        )
        let oldKey = MigrationURLSanitizer.normalizedKey(for: bookmark.url)
        var next = bookmarks
        if let idx = next.firstIndex(where: { MigrationURLSanitizer.normalizedKey(for: $0.url) == oldKey }) {
            next[idx] = updated
            reloadBookmarks(next, customFolders: customFolders)
            onBookmarksDidMutate?()
            return updated
        }
        return nil
    }

    /// Removes a bookmark from the store and immediately refreshes the Bookmarks Bar.
    @discardableResult
    public func performDeleteBookmark(_ bookmark: ImportedBookmark) -> Bool {
        if let store = boundStore {
            let removed = (try? store.removeBookmark(url: bookmark.url)) ?? false
            if removed {
                notifyStoreMutated(store)
            }
            return removed
        }

        let key = MigrationURLSanitizer.normalizedKey(for: bookmark.url)
        let beforeCount = bookmarks.count
        let filtered = bookmarks.filter { MigrationURLSanitizer.normalizedKey(for: $0.url) != key }
        guard filtered.count != beforeCount else { return false }
        reloadBookmarks(filtered, customFolders: customFolders)
        onBookmarksDidMutate?()
        return true
    }

    /// Adds a new web page bookmark into `folderPath`, persists, and immediately refreshes the bar.
    @discardableResult
    public func performAddPage(
        title: String,
        url: String,
        inFolderPath folderPath: [String]
    ) -> ImportedBookmark? {
        guard let normalizedURL = Self.normalizeBookmarkInputURL(url) else {
            return nil
        }
        let targetPath = folderPath.isEmpty ? defaultTopLevelFolderPath() : folderPath
        if let store = boundStore {
            let added = try? store.addBookmark(
                url: normalizedURL,
                title: title,
                folderPath: targetPath,
                sourceBrowser: .brave
            )
            if added != nil {
                notifyStoreMutated(store)
            }
            return added
        }

        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let added = ImportedBookmark(
            url: normalizedURL,
            title: trimmedTitle.isEmpty ? MigrationURLSanitizer.cleanTitle(nil, fallbackURL: normalizedURL) : trimmedTitle,
            folderPath: targetPath,
            sourceBrowser: .brave,
            dateAdded: Date(),
            faviconURL: nil,
            isIconOnly: trimmedTitle.isEmpty
        )
        var next = bookmarks
        next.append(added)
        reloadBookmarks(next, customFolders: customFolders)
        onBookmarksDidMutate?()
        return added
    }

    /// Creates a new (possibly empty) folder under `parentFolderPath`, persists, and immediately displays it on the bar.
    @discardableResult
    public func performAddFolder(
        name: String,
        inParentFolderPath parentFolderPath: [String]
    ) -> [String]? {
        let cleanedName = name
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedName.isEmpty else { return nil }

        let base = parentFolderPath.isEmpty ? defaultTopLevelFolderPath() : parentFolderPath
        let fullPath = base + [cleanedName]

        if let store = boundStore {
            let created = try? store.addFolder(path: fullPath)
            if created != nil {
                notifyStoreMutated(store)
            }
            return created
        }

        var nextFolders = customFolders
        if !nextFolders.contains(fullPath) {
            nextFolders.append(fullPath)
            reloadBookmarks(bookmarks, customFolders: nextFolders)
            onBookmarksDidMutate?()
        }
        return fullPath
    }

    /// Renames a folder (cascading to all nested bookmarks and subfolders) and immediately refreshes the bar.
    @discardableResult
    public func performRenameFolder(_ folder: BookmarkBarFolder, to newName: String) -> [String]? {
        let cleanedName = newName
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedName.isEmpty, !folder.path.isEmpty else { return nil }

        if let store = boundStore {
            let renamed = try? store.renameFolder(path: folder.path, newName: cleanedName)
            if renamed != nil {
                notifyStoreMutated(store)
            }
            return renamed
        }

        let newPath = Array(folder.path.dropLast()) + [cleanedName]
        let updatedBookmarks = bookmarks.map { bm -> ImportedBookmark in
            guard bm.folderPath.count >= folder.path.count,
                  Array(bm.folderPath.prefix(folder.path.count)) == folder.path
            else {
                return bm
            }
            let suffix = Array(bm.folderPath.dropFirst(folder.path.count))
            return ImportedBookmark(
                url: bm.url,
                title: bm.title,
                folderPath: newPath + suffix,
                sourceBrowser: bm.sourceBrowser,
                dateAdded: bm.dateAdded,
                faviconURL: bm.faviconURL,
                isIconOnly: bm.isIconOnly
            )
        }
        let updatedFolders = customFolders.map { path -> [String] in
            guard path.count >= folder.path.count,
                  Array(path.prefix(folder.path.count)) == folder.path
            else {
                return path
            }
            return newPath + Array(path.dropFirst(folder.path.count))
        }
        reloadBookmarks(updatedBookmarks, customFolders: updatedFolders)
        onBookmarksDidMutate?()
        return newPath
    }

    /// Deletes a folder along with all nested bookmarks and subfolders, and immediately refreshes the bar.
    @discardableResult
    public func performDeleteFolder(_ folder: BookmarkBarFolder) -> Int {
        guard !folder.path.isEmpty else { return 0 }

        if let store = boundStore {
            let removedCount = (try? store.deleteFolder(path: folder.path)) ?? 0
            notifyStoreMutated(store)
            return removedCount
        }

        let remainingBookmarks = bookmarks.filter { bm in
            !(bm.folderPath.count >= folder.path.count && Array(bm.folderPath.prefix(folder.path.count)) == folder.path)
        }
        let removedCount = bookmarks.count - remainingBookmarks.count
        let remainingFolders = customFolders.filter { path in
            !(path.count >= folder.path.count && Array(path.prefix(folder.path.count)) == folder.path)
        }
        reloadBookmarks(remainingBookmarks, customFolders: remainingFolders)
        onBookmarksDidMutate?()
        return removedCount
    }

    /// Normalizes a user-entered URL in bookmark dialogs (`github.com` -> `https://github.com`)
    /// while strictly rejecting unsafe non-`http`/`https` schemes (`javascript:`, `file:`, `data:`, etc.).
    public static func normalizeBookmarkInputURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("javascript:")
            || lower.hasPrefix("data:")
            || lower.hasPrefix("vbscript:")
            || lower.hasPrefix("file:")
            || lower.hasPrefix("chrome:")
            || lower.hasPrefix("about:")
        {
            return nil
        }

        let candidate: String
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            candidate = trimmed
        } else if !trimmed.contains(where: { $0.isWhitespace }) {
            let hostPart = trimmed.split(separator: "/", maxSplits: 1).first.map(String.init) ?? trimmed
            let hostOnly = hostPart.split(separator: ":", maxSplits: 1).first?.lowercased() ?? ""
            if hostOnly == "localhost" || hostOnly == "127.0.0.1" || hostOnly == "[::1]" {
                candidate = "http://\(trimmed)"
            } else {
                candidate = "https://\(trimmed)"
            }
        } else {
            return nil
        }

        return MigrationURLSanitizer.sanitize(candidate)
    }

    // MARK: - Appearance & Subview Lifecycle

    private var effectiveBookmarksBarDisplayMode: BookmarksBarDisplayMode {
        currentBookmarksBarModeProvider?() ?? currentBookmarksBarMode
    }

    private var effectiveAllBookmarksButtonVisible: Bool {
        isAllBookmarksButtonVisibleProvider?() ?? isAllBookmarksButtonVisible
    }

    private var isBarEmpty: Bool {
        topLevelBarNodes.isEmpty && otherRootFolders.isEmpty
    }

    private func applyAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = BookmarksBarPalette.barBackground.cgColor
            self.bottomSeparator.layer?.backgroundColor = BookmarksBarPalette.bottomSeparator.cgColor
            self.trailingSeparator.layer?.backgroundColor = BookmarksBarPalette.verticalDivider.cgColor
        }
        quickAccessIconView.contentTintColor = BookmarksBarPalette.secondaryIcon
        emptyPromptLabel.textColor = BookmarksBarPalette.promptText
        importButton.refreshAppearanceColors()
        overflowButton.refreshAppearanceColors()
        otherBookmarksButton?.refreshAppearanceColors()
        for view in topLevelItemViews {
            view.refreshAppearanceColors()
        }
        hoverTooltipController.refreshAppearance(from: window?.effectiveAppearance ?? effectiveAppearance)
    }

    private func rebuildItems() {
        hoverTooltipController.hide()
        for subview in itemsContainerView.subviews where subview !== dropIndicatorView {
            subview.removeFromSuperview()
        }
        topLevelItemViews.removeAll(keepingCapacity: true)
        otherBookmarksButton?.removeFromSuperview()
        otherBookmarksButton = nil
        overflowNodes = []
        overflowOtherFolders = []
        clearDropFeedback()

        if isBarEmpty {
            overflowButton.isHidden = true
            trailingSeparator.isHidden = true
            itemsContainerView.addSubview(emptyPromptLabel)
            itemsContainerView.addSubview(importButton)
            layoutBarContents()
            return
        }

        for (index, node) in topLevelBarNodes.enumerated() {
            switch node {
            case .bookmark(let bookmark):
                let button = BookmarkItemButton(
                    bookmark: bookmark,
                    index: index,
                    faviconCache: faviconCache
                ) { [weak self] in
                    self?.layoutBarContents()
                }
                button.target = self
                button.action = #selector(handleBookmarkButtonClicked(_:))
                button.contextMenuProvider = { [weak self] in
                    self?.buildBookmarkContextMenu(for: bookmark) ?? NSMenu()
                }
                button.onHoverEntered = { [weak self] hoveredButton in
                    self?.hoverTooltipController.scheduleShow(for: hoveredButton.bookmark, anchoredTo: hoveredButton)
                }
                button.onHoverExited = { [weak self] exitedButton in
                    self?.hoverTooltipController.handleMouseExited(from: exitedButton)
                }
                button.onDismissTooltip = { [weak self] in
                    self?.hoverTooltipController.hide()
                }
                button.translatesAutoresizingMaskIntoConstraints = true
                itemsContainerView.addSubview(button)
                topLevelItemViews.append(button)

            case .folder(let folder):
                let button = BookmarkFolderButton(folder: folder, index: index)
                button.target = self
                button.action = #selector(handleFolderButtonClicked(_:))
                button.contextMenuProvider = { [weak self] in
                    self?.buildFolderContextMenu(for: folder) ?? NSMenu()
                }
                button.translatesAutoresizingMaskIntoConstraints = true
                itemsContainerView.addSubview(button)
                topLevelItemViews.append(button)
            }
        }
        if dropIndicatorView.superview !== itemsContainerView {
            itemsContainerView.addSubview(dropIndicatorView)
        }

        let allBookmarksFolder = buildAllBookmarksButtonFolder()
        let trailingButton = BookmarkFolderButton(
            folder: allBookmarksFolder,
            index: -1,
            accessibilityID: "prism.bookmarksBar.otherBookmarksButton"
        )
        trailingButton.target = self
        trailingButton.action = #selector(handleOtherBookmarksButtonClicked(_:))
        trailingButton.contextMenuProvider = { [weak self] in
            self?.buildEmptyAreaContextMenu() ?? NSMenu()
        }
        trailingButton.translatesAutoresizingMaskIntoConstraints = true
        addSubview(trailingButton)
        otherBookmarksButton = trailingButton

        layoutBarContents()
    }

    private func buildAllBookmarksButtonFolder() -> BookmarkBarFolder {
        let title = barText(.allBookmarks)
        var children: [BookmarkBarNode] = []

        if otherRootFolders.count == 1, let singleOther = otherRootFolders.first {
            children.append(contentsOf: singleOther.children)
        } else if !otherRootFolders.isEmpty {
            children.append(contentsOf: otherRootFolders.map { .folder($0) })
        }

        if !topLevelBarNodes.isEmpty {
            if children.isEmpty {
                children.append(contentsOf: topLevelBarNodes)
            } else {
                let barSubfolder = BookmarkBarFolder(
                    name: barText(.bookmarksBarRootLabel),
                    path: defaultTopLevelFolderPath(),
                    children: topLevelBarNodes
                )
                children.append(.folder(barSubfolder))
            }
        }

        return BookmarkBarFolder(name: title, path: [title], children: children)
    }

    private func layoutBarContents() {
        let totalWidth = bounds.width > 0 ? bounds.width : Self.fallbackLayoutWidth
        let barHeight = max(Self.expandedHeight - 1, bounds.height - 1)
        let leadingX = Self.leadingEdgeInset + Self.quickAccessSize + Self.quickAccessSpacing
        let containerWidth = max(0, totalWidth - leadingX)
        let centerY = floor((barHeight - Self.pillHeight) / 2)

        if isBarEmpty {
            overflowButton.isHidden = true
            trailingSeparator.isHidden = true
            emptyPromptLabel.sizeToFit()
            importButton.sizeToFit()
            let labelY = floor((barHeight - emptyPromptLabel.frame.height) / 2)
            emptyPromptLabel.frame = NSRect(
                x: 0,
                y: labelY,
                width: emptyPromptLabel.frame.width,
                height: emptyPromptLabel.frame.height
            )
            let importY = floor((barHeight - importButton.frame.height) / 2)
            importButton.frame = NSRect(
                x: emptyPromptLabel.frame.maxX + 8,
                y: importY,
                width: importButton.frame.width,
                height: importButton.frame.height
            )
            return
        }

        // Determine trailing reserved width for the Brave-aligned "所有書籤" button when enabled and fits.
        var trailingCursor = totalWidth - Self.trailingEdgeInset
        var showAllBookmarksButton = false
        let allButtonEnabled = effectiveAllBookmarksButtonVisible

        if allButtonEnabled, let otherBtn = otherBookmarksButton {
            let otherButtonWidth = otherBtn.preferredWidth
            let minNeededForOther = otherButtonWidth + Self.trailingDividerWidth + Self.trailingDividerSpacing * 2 + Self.overflowButtonWidth + 40
            if containerWidth >= minNeededForOther {
                showAllBookmarksButton = true
                otherBtn.isHidden = false
                trailingCursor -= otherButtonWidth
                otherBtn.frame = NSRect(x: trailingCursor, y: centerY, width: otherButtonWidth, height: Self.pillHeight)

                trailingSeparator.isHidden = false
                trailingCursor -= Self.trailingDividerSpacing
                trailingSeparator.frame = NSRect(
                    x: trailingCursor - Self.trailingDividerWidth,
                    y: floor((barHeight - 14) / 2),
                    width: Self.trailingDividerWidth,
                    height: 14
                )
                trailingCursor -= (Self.trailingDividerWidth + Self.trailingDividerSpacing)
            } else {
                otherBtn.isHidden = true
                trailingSeparator.isHidden = true
            }
        } else {
            otherBookmarksButton?.isHidden = true
            trailingSeparator.isHidden = true
        }

        let maxItemsWidthWithoutOverflow = max(0, trailingCursor - leadingX)
        let itemWidths = topLevelItemViews.map { $0.preferredWidth }

        let totalItemsWidth: CGFloat = itemWidths.enumerated().reduce(0) { acc, pair in
            acc + pair.element + (pair.offset > 0 ? Self.itemSpacing : 0)
        }

        let hasHiddenOtherFolders = !otherRootFolders.isEmpty && !showAllBookmarksButton && allButtonEnabled
        let needsOverflow = totalItemsWidth > maxItemsWidthWithoutOverflow || hasHiddenOtherFolders

        let effectiveItemsLimit: CGFloat
        if needsOverflow {
            let overflowX = max(leadingX, trailingCursor - Self.overflowButtonWidth)
            overflowButton.isHidden = false
            overflowButton.frame = NSRect(
                x: overflowX,
                y: centerY,
                width: Self.overflowButtonWidth,
                height: Self.pillHeight
            )
            effectiveItemsLimit = max(0, overflowX - Self.itemSpacing - leadingX)
        } else {
            overflowButton.isHidden = true
            effectiveItemsLimit = maxItemsWidthWithoutOverflow
        }

        var cursorX: CGFloat = 0
        var visibleCount = 0

        for (index, itemView) in topLevelItemViews.enumerated() {
            let itemWidth = itemWidths[index]
            let spacingBefore = (visibleCount > 0) ? Self.itemSpacing : 0
            if cursorX + spacingBefore + itemWidth <= effectiveItemsLimit {
                cursorX += spacingBefore
                itemView.isHidden = false
                itemView.frame = NSRect(x: cursorX, y: centerY, width: itemWidth, height: Self.pillHeight)
                cursorX += itemWidth
                visibleCount += 1
            } else {
                itemView.isHidden = true
            }
        }

        if visibleCount < topLevelBarNodes.count {
            overflowNodes = Array(topLevelBarNodes[visibleCount...])
        } else {
            overflowNodes = []
        }
        overflowOtherFolders = hasHiddenOtherFolders ? otherRootFolders : []
        hoverTooltipController.reconcileAnchorAfterLayout()
    }

    // MARK: - Native NSMenu Construction (Nested Folders + Favicons)

    private func buildMenu(
        for nodes: [BookmarkBarNode],
        trailingFolders: [BookmarkBarFolder]
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        if nodes.isEmpty && trailingFolders.isEmpty {
            let emptyItem = NSMenuItem(title: barText(.emptyFolder), action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
            return menu
        }

        for node in nodes {
            menu.addItem(makeMenuItem(for: node))
        }

        if !trailingFolders.isEmpty {
            if !nodes.isEmpty {
                menu.addItem(.separator())
            }
            for folder in trailingFolders {
                menu.addItem(makeMenuItem(for: .folder(folder)))
            }
        }

        return menu
    }

    private func makeMenuItem(for node: BookmarkBarNode) -> NSMenuItem {
        switch node {
        case .bookmark(let bookmark):
            let fullTitle = Self.resolvedDisplayTitle(for: bookmark)
            let truncatedTitle = Self.truncateMenuTitle(fullTitle, maxLength: 52)
            let item = NSMenuItem(
                title: truncatedTitle,
                action: #selector(handleMenuBookmarkSelected(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = bookmark
            item.toolTip = "\(fullTitle)\n\(bookmark.url)"
            item.isEnabled = true

            if let cached = faviconCache.cachedFavicon(
                forPageURL: bookmark.url,
                explicitIconURL: bookmark.faviconURL
            ) {
                item.image = Self.makeMenuIcon(from: cached)
            } else {
                item.image = Self.makeDefaultBookmarkIcon(for: bookmark.url)
                faviconCache.loadFavicon(
                    forPageURL: bookmark.url,
                    explicitIconURL: bookmark.faviconURL
                ) { [weak item] loadedImage in
                    guard let item, let loadedImage else { return }
                    item.image = Self.makeMenuIcon(from: loadedImage)
                }
            }
            return item

        case .folder(let folder):
            let title = Self.truncateMenuTitle(folder.name, maxLength: 44)
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.image = Self.makeFolderSymbolImage()
            item.submenu = buildMenu(for: folder.children, trailingFolders: [])
            item.isEnabled = true
            return item
        }
    }

    // MARK: - Native Brave-Style Bookmark Editor Modal Presentation

    /// Presents the centered Brave-style modal dialog to edit an existing bookmark.
    public func presentEditBookmarkDialog(for bookmark: ImportedBookmark) {
        presentEditorModal(mode: .editBookmark(bookmark))
    }

    /// Presents the centered Brave-style modal dialog to add a new bookmark inside `folderPath`.
    public func presentAddPageDialog(inFolderPath folderPath: [String]) {
        presentEditorModal(mode: .addBookmark(initialFolderPath: folderPath, initialURL: "https://"))
    }

    /// Presents the centered Brave-style modal dialog to create a new folder under `parentPath`.
    public func presentAddFolderDialog(inParentFolderPath parentPath: [String]) {
        presentEditorModal(mode: .addFolder(initialParentPath: parentPath))
    }

    /// Presents the compact centered Brave-style modal dialog to rename `folder`.
    public func presentRenameFolderDialog(for folder: BookmarkBarFolder) {
        presentEditorModal(mode: .renameFolder(folder))
    }

    private func presentEditorModal(mode: BookmarkEditorMode) {
        hoverTooltipController.hide()
        guard let hostWindow = window ?? NSApp.keyWindow ?? NSApp.mainWindow else {
            return
        }
        editorModalController.present(
            in: hostWindow,
            mode: mode,
            bookmarks: bookmarks,
            customFolders: customFolders,
            onCreateInlineFolder: { [weak self] parentPath, folderName in
                self?.performAddFolder(name: folderName, inParentFolderPath: parentPath)
            },
            onConfirm: { [weak self] result in
                guard let self else { return }
                switch result {
                case let .editBookmark(original, newTitle, newURL, newFolderPath):
                    _ = self.performEditBookmark(
                        original,
                        newTitle: newTitle,
                        newURL: newURL,
                        newFolderPath: newFolderPath
                    )
                case let .addBookmark(title, url, folderPath):
                    _ = self.performAddPage(title: title, url: url, inFolderPath: folderPath)
                case let .addFolder(name, parentPath):
                    _ = self.performAddFolder(name: name, inParentFolderPath: parentPath)
                case let .renameFolder(folder, newName):
                    _ = self.performRenameFolder(folder, to: newName)
                }
            }
        )
    }

    // MARK: - Internal Helpers

    private func notifyStoreMutated(_ store: BookmarkHistoryStore) {
        refresh(from: store)
        onBookmarksDidMutate?()
        BookmarkHistoryBroadcast.postDidChange(center: notificationCenter)
    }

    private func defaultTopLevelFolderPath() -> [String] {
        for bm in bookmarks {
            if let first = bm.folderPath.first, BookmarkBarTreeBuilder.isBookmarksBarRoot(first) {
                return [first]
            }
        }
        return [BookmarkBarTreeBuilder.defaultBookmarksBarRootName]
    }

    private func targetFolderPath(for bookmark: ImportedBookmark) -> [String] {
        let cleaned = bookmark.folderPath
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return cleaned.isEmpty ? defaultTopLevelFolderPath() : cleaned
    }

    private func setClipboardBookmark(_ bookmark: ImportedBookmark?) {
        localClipboardBookmark = bookmark
        if bookmarkPasteboard === NSPasteboard.general {
            Self.sharedClipboardBookmark = bookmark
        }
    }

    private func currentStoredClipboardBookmark() -> ImportedBookmark? {
        if bookmarkPasteboard === NSPasteboard.general {
            return Self.sharedClipboardBookmark ?? localClipboardBookmark
        }
        return localClipboardBookmark
    }

    private func resolveClipboardBookmarkForPaste() -> ImportedBookmark? {
        let pasteboardString = bookmarkPasteboard.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if let stored = currentStoredClipboardBookmark() {
            if pasteboardString == nil || pasteboardString == stored.url {
                return stored
            }
        }

        if let rawText = pasteboardString,
           let safeURL = MigrationURLSanitizer.sanitize(rawText)
        {
            return ImportedBookmark(
                url: safeURL,
                title: MigrationURLSanitizer.cleanTitle(nil, fallbackURL: safeURL),
                folderPath: defaultTopLevelFolderPath(),
                sourceBrowser: .brave,
                dateAdded: Date(),
                faviconURL: nil,
                isIconOnly: false
            )
        }
        return nil
    }

    private nonisolated static func resolvedDisplayTitle(for bookmark: ImportedBookmark) -> String {
        let trimmed = bookmark.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? AddressBarInputResolver.displayTitle(for: bookmark.url) : trimmed
    }

    private static func truncateMenuTitle(_ text: String, maxLength: Int) -> String {
        guard text.count > maxLength else { return text }
        let prefixEnd = text.index(text.startIndex, offsetBy: max(1, maxLength - 1))
        return "\(text[..<prefixEnd])…"
    }

    private static func makeMenuIcon(from image: NSImage) -> NSImage {
        let copy = (image.copy() as? NSImage) ?? image
        copy.size = NSSize(width: 16, height: 16)
        copy.isTemplate = false
        return copy
    }

    internal static func makeDefaultBookmarkIcon(for urlString: String) -> NSImage {
        let isWebURL = urlString.lowercased().hasPrefix("http://") || urlString.lowercased().hasPrefix("https://")
        let symbol = NSImage(
            systemSymbolName: isWebURL ? "globe" : "bookmark",
            accessibilityDescription: "Bookmark"
        )?.withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
        let img = symbol ?? FaviconCache.defaultGlobeImage()
        img.isTemplate = true
        return img
    }

    internal static func makeFolderSymbolImage() -> NSImage {
        let symbol = NSImage(
            systemSymbolName: "folder",
            accessibilityDescription: "資料夾"
        )?.withSymbolConfiguration(.init(pointSize: 14.5, weight: .regular))
        let img = symbol ?? NSImage(size: NSSize(width: 16, height: 16))
        img.isTemplate = true
        return img
    }

    // MARK: - Drag-and-Drop Reordering & Draggable Floating Dropdown

    private enum BarDropTarget {
        case insertBefore(node: BookmarkBarNode?, indicatorX: CGFloat)
        case intoFolder(folder: BookmarkBarFolder, button: BookmarkFolderButton)
    }

    private func clearDropFeedback() {
        dropIndicatorView.isHidden = true
        highlightedDropFolderButton?.setDropTargeted(false)
        highlightedDropFolderButton = nil
    }

    private func resolveDropTarget(atContainerPoint point: NSPoint) -> BarDropTarget {
        let visibleItems = topLevelItemViews.enumerated().filter { !$0.element.isHidden }
        guard !visibleItems.isEmpty else {
            return .insertBefore(node: nil, indicatorX: 2)
        }
        for (index, view) in visibleItems {
            let frame = view.frame
            if point.x >= frame.minX && point.x <= frame.maxX {
                if let folderButton = view as? BookmarkFolderButton {
                    let edgeMargin = max(6, frame.width * 0.2)
                    if point.x >= frame.minX + edgeMargin && point.x <= frame.maxX - edgeMargin {
                        return .intoFolder(folder: folderButton.folder, button: folderButton)
                    }
                }
                if point.x < frame.midX {
                    return .insertBefore(node: topLevelBarNodes[index], indicatorX: max(0, frame.minX - 2))
                } else {
                    let nextNode = (index + 1 < topLevelBarNodes.count) ? topLevelBarNodes[index + 1] : nil
                    return .insertBefore(node: nextNode, indicatorX: frame.maxX + 1)
                }
            }
            if point.x < frame.minX {
                return .insertBefore(node: topLevelBarNodes[index], indicatorX: max(0, frame.minX - 2))
            }
        }
        let lastMaxX = visibleItems.last?.element.frame.maxX ?? 2
        return .insertBefore(node: nil, indicatorX: lastMaxX + 2)
    }

    fileprivate func handleDragUpdated(inContainerPoint point: NSPoint, pasteboard: NSPasteboard) -> NSDragOperation {
        hoverTooltipController.hide()
        guard BookmarkDragPayload.decode(from: pasteboard) != nil else {
            clearDropFeedback()
            return []
        }
        let target = resolveDropTarget(atContainerPoint: point)
        switch target {
        case .insertBefore(_, let indicatorX):
            highlightedDropFolderButton?.setDropTargeted(false)
            highlightedDropFolderButton = nil
            dropIndicatorView.frame = NSRect(x: indicatorX, y: 3, width: 2, height: max(18, itemsContainerView.bounds.height - 6))
            dropIndicatorView.isHidden = false
            itemsContainerView.addSubview(dropIndicatorView, positioned: .above, relativeTo: nil)
        case .intoFolder(_, let button):
            dropIndicatorView.isHidden = true
            if highlightedDropFolderButton !== button {
                highlightedDropFolderButton?.setDropTargeted(false)
                button.setDropTargeted(true)
                highlightedDropFolderButton = button
            }
        }
        return .move
    }

    fileprivate func handleDragExited() {
        clearDropFeedback()
    }

    fileprivate func handlePerformDrop(atContainerPoint point: NSPoint, pasteboard: NSPasteboard) -> Bool {
        defer { clearDropFeedback() }
        guard let payload = BookmarkDragPayload.decode(from: pasteboard) else {
            return false
        }
        let target = resolveDropTarget(atContainerPoint: point)
        switch target {
        case .insertBefore(let beforeNode, _):
            var beforeURL: String?
            var beforeFolderPath: [String]?
            if let beforeNode {
                switch beforeNode {
                case .bookmark(let bm): beforeURL = bm.url
                case .folder(let folder): beforeFolderPath = folder.path
                }
            }
            return performMove(payload: payload, toFolderPath: defaultTopLevelFolderPath(), beforeBookmarkURL: beforeURL, beforeFolderPath: beforeFolderPath)
        case .intoFolder(let folder, _):
            return performMove(payload: payload, toFolderPath: folder.path, beforeBookmarkURL: nil, beforeFolderPath: nil)
        }
    }

    @discardableResult
    fileprivate func performMove(
        payload: BookmarkDragPayload,
        toFolderPath destinationFolderPath: [String],
        beforeBookmarkURL: String?,
        beforeFolderPath: [String]?
    ) -> Bool {
        let targetFolder = destinationFolderPath.isEmpty ? defaultTopLevelFolderPath() : destinationFolderPath
        if let store = boundStore {
            let moved: Bool
            switch payload.kind {
            case .bookmark:
                guard let url = payload.url else { return false }
                moved = (try? store.moveBookmark(
                    url: url,
                    toFolderPath: targetFolder,
                    beforeBookmarkURL: beforeBookmarkURL,
                    beforeFolderPath: beforeFolderPath
                )) ?? false
            case .folder:
                guard !payload.folderPath.isEmpty else { return false }
                moved = (try? store.moveFolder(
                    path: payload.folderPath,
                    toParentPath: targetFolder,
                    beforeBookmarkURL: beforeBookmarkURL,
                    beforeFolderPath: beforeFolderPath
                )) ?? false
            }
            if moved {
                notifyStoreMutated(store)
            }
            return moved
        }
        return false
    }

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let point = itemsContainerView.convert(sender.draggingLocation, from: nil)
        return handleDragUpdated(inContainerPoint: point, pasteboard: sender.draggingPasteboard)
    }

    public override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let point = itemsContainerView.convert(sender.draggingLocation, from: nil)
        return handleDragUpdated(inContainerPoint: point, pasteboard: sender.draggingPasteboard)
    }

    public override func draggingExited(_ sender: NSDraggingInfo?) {
        handleDragExited()
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let point = itemsContainerView.convert(sender.draggingLocation, from: nil)
        return handlePerformDrop(atContainerPoint: point, pasteboard: sender.draggingPasteboard)
    }

    private func presentDraggableDropdown(nodes: [BookmarkBarNode], trailingFolders: [BookmarkBarFolder], targetFolderPath: [String], anchorView: NSView) {
        hoverTooltipController.hide()
        dismissActiveDropdown()
        var combined = nodes
        combined.append(contentsOf: trailingFolders.map { .folder($0) })
        let controller = BookmarkDraggableDropdownController(
            nodes: combined,
            folderPath: targetFolderPath,
            faviconCache: faviconCache,
            emptyLabel: barText(.emptyFolder),
            onSelectBookmark: { [weak self] bookmark in
                guard let self else { return }
                self.dismissActiveDropdown()
                self.delegate?.bookmarksBarView(self, didSelectBookmark: bookmark)
            },
            onBookmarkContextMenu: { [weak self] bookmark in
                self?.buildBookmarkContextMenu(for: bookmark) ?? NSMenu()
            },
            onFolderContextMenu: { [weak self] folder in
                self?.buildFolderContextMenu(for: folder) ?? NSMenu()
            },
            onPerformDrop: { [weak self] payload, destFolder, beforeURL, beforeFolder in
                guard let self else { return false }
                let ok = self.performMove(
                    payload: payload,
                    toFolderPath: destFolder,
                    beforeBookmarkURL: beforeURL,
                    beforeFolderPath: beforeFolder
                )
                if ok { self.dismissActiveDropdown() }
                return ok
            },
            onClosed: { [weak self] in
                self?.activeDropdownController = nil
            }
        )
        activeDropdownController = controller
        controller.show(relativeTo: anchorView)
    }

    // MARK: - Primary Click Actions

    @objc private func handleBookmarkButtonClicked(_ sender: NSButton) {
        guard let button = sender as? BookmarkItemButton else { return }
        hoverTooltipController.hide()
        dismissActiveDropdown()
        delegate?.bookmarksBarView(self, didSelectBookmark: button.bookmark)
    }

    @objc private func handleFolderButtonClicked(_ sender: NSButton) {
        guard let button = sender as? BookmarkFolderButton else { return }
        hoverTooltipController.hide()
        presentDraggableDropdown(
            nodes: button.folder.children,
            trailingFolders: [],
            targetFolderPath: button.folder.path,
            anchorView: button
        )
    }

    @objc private func handleOtherBookmarksButtonClicked(_ sender: NSButton) {
        guard let button = sender as? BookmarkFolderButton else { return }
        hoverTooltipController.hide()
        presentDraggableDropdown(
            nodes: button.folder.children,
            trailingFolders: [],
            targetFolderPath: button.folder.path,
            anchorView: button
        )
    }

    @objc private func handleOverflowButtonClicked(_ sender: NSButton) {
        hoverTooltipController.hide()
        presentDraggableDropdown(
            nodes: overflowNodes,
            trailingFolders: overflowOtherFolders,
            targetFolderPath: defaultTopLevelFolderPath(),
            anchorView: sender
        )
    }

    @objc private func handleMenuBookmarkSelected(_ sender: NSMenuItem) {
        guard let bookmark = sender.representedObject as? ImportedBookmark else { return }
        hoverTooltipController.hide()
        delegate?.bookmarksBarView(self, didSelectBookmark: bookmark)
    }

    @objc private func handleImportClicked() {
        hoverTooltipController.hide()
        delegate?.bookmarksBarViewDidRequestImport(self)
    }

    // MARK: - Context Menu Action Handlers

    @objc private func handleContextOpenInNewTab(_ sender: NSMenuItem) {
        guard let bookmark = (sender.representedObject as? BookmarkContextPayload)?.bookmark else { return }
        if let handler = onOpenURLInNewTab {
            handler(bookmark.url)
        } else {
            delegate?.bookmarksBarView(self, didSelectBookmark: bookmark)
        }
    }

    @objc private func handleContextOpenInNewWindow(_ sender: NSMenuItem) {
        guard let bookmark = (sender.representedObject as? BookmarkContextPayload)?.bookmark else { return }
        onOpenURLInNewWindow?(bookmark.url)
    }

    @objc private func handleContextOpenInSidePanel(_ sender: NSMenuItem) {
        guard let bookmark = (sender.representedObject as? BookmarkContextPayload)?.bookmark else { return }
        onOpenURLInSidePanel?(bookmark.url)
    }

    @objc private func handleContextOpenInIncognitoWindow(_ sender: NSMenuItem) {
        guard let bookmark = (sender.representedObject as? BookmarkContextPayload)?.bookmark else { return }
        onOpenURLInIncognitoWindow?(bookmark.url)
    }

    @objc private func handleContextOpenAllInNewTabs(_ sender: NSMenuItem) {
        guard let folder = (sender.representedObject as? BookmarkContextPayload)?.folder else { return }
        let items = folder.allBookmarks
        guard !items.isEmpty else { return }
        if let handler = onOpenURLInNewTab {
            for bm in items {
                handler(bm.url)
            }
        } else if let first = items.first {
            delegate?.bookmarksBarView(self, didSelectBookmark: first)
        }
    }

    @objc private func handleContextEditBookmark(_ sender: NSMenuItem) {
        guard let bookmark = (sender.representedObject as? BookmarkContextPayload)?.bookmark else { return }
        presentEditBookmarkDialog(for: bookmark)
    }

    @objc private func handleContextCutBookmark(_ sender: NSMenuItem) {
        guard let bookmark = (sender.representedObject as? BookmarkContextPayload)?.bookmark else { return }
        _ = performCutBookmark(bookmark)
    }

    @objc private func handleContextCopyBookmark(_ sender: NSMenuItem) {
        guard let bookmark = (sender.representedObject as? BookmarkContextPayload)?.bookmark else { return }
        performCopyBookmark(bookmark)
    }

    @objc private func handleContextPasteBookmark(_ sender: NSMenuItem) {
        let folderPath = (sender.representedObject as? BookmarkContextPayload)?.folderPath
            ?? defaultTopLevelFolderPath()
        _ = performPasteBookmark(intoFolderPath: folderPath)
    }

    @objc private func handleContextDeleteBookmark(_ sender: NSMenuItem) {
        guard let bookmark = (sender.representedObject as? BookmarkContextPayload)?.bookmark else { return }
        _ = performDeleteBookmark(bookmark)
    }

    @objc private func handleContextAddPage(_ sender: NSMenuItem) {
        let folderPath = (sender.representedObject as? BookmarkContextPayload)?.folderPath
            ?? defaultTopLevelFolderPath()
        presentAddPageDialog(inFolderPath: folderPath)
    }

    @objc private func handleContextAddFolder(_ sender: NSMenuItem) {
        let parentPath = (sender.representedObject as? BookmarkContextPayload)?.folderPath
            ?? defaultTopLevelFolderPath()
        presentAddFolderDialog(inParentFolderPath: parentPath)
    }

    @objc private func handleContextRenameFolder(_ sender: NSMenuItem) {
        guard let folder = (sender.representedObject as? BookmarkContextPayload)?.folder else { return }
        presentRenameFolderDialog(for: folder)
    }

    @objc private func handleContextDeleteFolder(_ sender: NSMenuItem) {
        guard let folder = (sender.representedObject as? BookmarkContextPayload)?.folder else { return }
        _ = performDeleteFolder(folder)
    }

    @objc private func handleContextOpenBookmarkManager(_ sender: NSMenuItem) {
        if let handler = onOpenBookmarkManager {
            handler()
        } else {
            onOpenURLInNewTab?(AddressBarInputResolver.bookmarksURL)
        }
    }

    @objc private func handleContextSelectBookmarksBarMode(_ sender: NSMenuItem) {
        guard let mode = (sender.representedObject as? BookmarkContextPayload)?.displayMode else { return }
        currentBookmarksBarMode = mode
        onChangeBookmarksBarMode?(mode)
    }

    @objc private func handleContextToggleAllBookmarksButton(_ sender: NSMenuItem) {
        let nextVisible = !effectiveAllBookmarksButtonVisible
        isAllBookmarksButtonVisible = nextVisible
        onToggleAllBookmarksButton?(nextVisible)
        layoutBarContents()
    }

    // MARK: - Multi-Locale Bookmarks Bar Copy (`PrismL10n` Aware)

    private enum BarContextStringKey {
        case openInNewTab
        case openInNewWindow
        case openInSidePanel
        case openInIncognitoWindow
        case openAllInNewTabs
        case editEllipsis
        case renameEllipsis
        case cut
        case copy
        case paste
        case delete
        case deleteFolder
        case addPageEllipsis
        case addFolderEllipsis
        case openBookmarkManager
        case showBookmarksBar
        case modeAlways
        case modeNewTabOnly
        case modeNever
        case showAllBookmarksButton
        case allBookmarks
        case bookmarksBarRootLabel
        case emptyFolder
        case editBookmarkDialogTitle
        case addPageDialogTitle
        case addFolderDialogTitle
        case renameFolderDialogTitle
        case fieldName
        case fieldURL
        case fieldFolder
        case iconOnlyNamePlaceholder
        case newFolderDefaultName
        case save
        case add
        case cancel
    }

    private func barText(_ key: BarContextStringKey) -> String {
        switch PrismL10n.currentLanguage {
        case .zhHant:
            switch key {
            case .openInNewTab: return "在新分頁中開啟"
            case .openInNewWindow: return "在新視窗中開啟"
            case .openInSidePanel: return "在側邊欄開啟"
            case .openInIncognitoWindow: return "在無痕視窗中開啟"
            case .openAllInNewTabs: return "在新分頁中開啟全部"
            case .editEllipsis: return "編輯…"
            case .renameEllipsis: return "重新命名…"
            case .cut: return "剪下"
            case .copy: return "複製"
            case .paste: return "貼上"
            case .delete: return "刪除"
            case .deleteFolder: return "刪除資料夾"
            case .addPageEllipsis: return "新增網頁…"
            case .addFolderEllipsis: return "新增資料夾…"
            case .openBookmarkManager: return "開啟書籤管理員"
            case .showBookmarksBar: return "顯示書籤列"
            case .modeAlways: return "永遠顯示"
            case .modeNewTabOnly: return "僅在新分頁顯示"
            case .modeNever: return "永不顯示"
            case .showAllBookmarksButton: return "顯示所有書籤按鈕"
            case .allBookmarks: return "所有書籤"
            case .bookmarksBarRootLabel: return "書籤列"
            case .emptyFolder: return "（空的資料夾）"
            case .editBookmarkDialogTitle: return "編輯書籤"
            case .addPageDialogTitle: return "新增網頁"
            case .addFolderDialogTitle: return "新增資料夾"
            case .renameFolderDialogTitle: return "重新命名資料夾"
            case .fieldName: return "名稱："
            case .fieldURL: return "網址："
            case .fieldFolder: return "資料夾："
            case .iconOnlyNamePlaceholder: return "留空以僅顯示網站圖示"
            case .newFolderDefaultName: return "新資料夾"
            case .save: return "儲存"
            case .add: return "新增"
            case .cancel: return "取消"
            }
        case .zhHans:
            switch key {
            case .openInNewTab: return "在新标签页中打开"
            case .openInNewWindow: return "在新窗口中打开"
            case .openInSidePanel: return "在侧边栏打开"
            case .openInIncognitoWindow: return "在无痕窗口中打开"
            case .openAllInNewTabs: return "在新标签页中打开全部"
            case .editEllipsis: return "编辑…"
            case .renameEllipsis: return "重命名…"
            case .cut: return "剪切"
            case .copy: return "复制"
            case .paste: return "粘贴"
            case .delete: return "删除"
            case .deleteFolder: return "删除文件夹"
            case .addPageEllipsis: return "添加网页…"
            case .addFolderEllipsis: return "添加文件夹…"
            case .openBookmarkManager: return "打开书签管理器"
            case .showBookmarksBar: return "显示书签栏"
            case .modeAlways: return "始终显示"
            case .modeNewTabOnly: return "仅在新标签页显示"
            case .modeNever: return "永不显示"
            case .showAllBookmarksButton: return "显示所有书签按钮"
            case .allBookmarks: return "所有书签"
            case .bookmarksBarRootLabel: return "书签栏"
            case .emptyFolder: return "（空文件夹）"
            case .editBookmarkDialogTitle: return "编辑书签"
            case .addPageDialogTitle: return "添加网页"
            case .addFolderDialogTitle: return "添加文件夹"
            case .renameFolderDialogTitle: return "重命名文件夹"
            case .fieldName: return "名称："
            case .fieldURL: return "网址："
            case .fieldFolder: return "文件夹："
            case .iconOnlyNamePlaceholder: return "留空以仅显示网站图标"
            case .newFolderDefaultName: return "新建文件夹"
            case .save: return "保存"
            case .add: return "添加"
            case .cancel: return "取消"
            }
        case .english:
            switch key {
            case .openInNewTab: return "Open in new tab"
            case .openInNewWindow: return "Open in new window"
            case .openInSidePanel: return "Open in side panel"
            case .openInIncognitoWindow: return "Open in private window"
            case .openAllInNewTabs: return "Open all in new tabs"
            case .editEllipsis: return "Edit…"
            case .renameEllipsis: return "Rename…"
            case .cut: return "Cut"
            case .copy: return "Copy"
            case .paste: return "Paste"
            case .delete: return "Delete"
            case .deleteFolder: return "Delete folder"
            case .addPageEllipsis: return "Add page…"
            case .addFolderEllipsis: return "Add folder…"
            case .openBookmarkManager: return "Bookmark manager"
            case .showBookmarksBar: return "Show bookmarks bar"
            case .modeAlways: return "Always"
            case .modeNewTabOnly: return "Only on new tab page"
            case .modeNever: return "Never"
            case .showAllBookmarksButton: return "Show All Bookmarks button"
            case .allBookmarks: return "All Bookmarks"
            case .bookmarksBarRootLabel: return "Bookmarks Bar"
            case .emptyFolder: return "(Empty Folder)"
            case .editBookmarkDialogTitle: return "Edit Bookmark"
            case .addPageDialogTitle: return "Add Page"
            case .addFolderDialogTitle: return "Add Folder"
            case .renameFolderDialogTitle: return "Rename Folder"
            case .fieldName: return "Name:"
            case .fieldURL: return "URL:"
            case .fieldFolder: return "Folder:"
            case .iconOnlyNamePlaceholder: return "Leave blank for icon only"
            case .newFolderDefaultName: return "New Folder"
            case .save: return "Save"
            case .add: return "Add"
            case .cancel: return "Cancel"
            }
        case .japanese:
            switch key {
            case .openInNewTab: return "新しいタブで開く"
            case .openInNewWindow: return "新しいウィンドウで開く"
            case .openInSidePanel: return "サイドパネルで開く"
            case .openInIncognitoWindow: return "プライベートウィンドウで開く"
            case .openAllInNewTabs: return "すべて新しいタブで開く"
            case .editEllipsis: return "編集…"
            case .renameEllipsis: return "名前を変更…"
            case .cut: return "切り取り"
            case .copy: return "コピー"
            case .paste: return "貼り付け"
            case .delete: return "削除"
            case .deleteFolder: return "フォルダを削除"
            case .addPageEllipsis: return "ページを追加…"
            case .addFolderEllipsis: return "フォルダを追加…"
            case .openBookmarkManager: return "ブックマークマネージャを開く"
            case .showBookmarksBar: return "ブックマークバーを表示"
            case .modeAlways: return "常に表示"
            case .modeNewTabOnly: return "新しいタブのみ表示"
            case .modeNever: return "表示しない"
            case .showAllBookmarksButton: return "「すべてのブックマーク」ボタンを表示"
            case .allBookmarks: return "すべてのブックマーク"
            case .bookmarksBarRootLabel: return "ブックマークバー"
            case .emptyFolder: return "（空のフォルダ）"
            case .editBookmarkDialogTitle: return "ブックマークを編集"
            case .addPageDialogTitle: return "ページを追加"
            case .addFolderDialogTitle: return "フォルダを追加"
            case .renameFolderDialogTitle: return "フォルダ名を変更"
            case .fieldName: return "名前："
            case .fieldURL: return "URL："
            case .fieldFolder: return "フォルダ："
            case .iconOnlyNamePlaceholder: return "空欄でアイコンのみ表示"
            case .newFolderDefaultName: return "新しいフォルダ"
            case .save: return "保存"
            case .add: return "追加"
            case .cancel: return "キャンセル"
            }
        }
    }
}

// MARK: - RAII Notification Observer Box (Swift 6 Safe Cleanup)

private final class BookmarksBarFaviconObserverBox: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(token: NSObjectProtocol, center: NotificationCenter)] = []

    func add(token: NSObjectProtocol, center: NotificationCenter) {
        lock.lock()
        entries.append((token, center))
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        let snapshot = entries
        entries.removeAll()
        lock.unlock()
        for entry in snapshot {
            entry.center.removeObserver(entry.token)
        }
    }

    deinit {
        removeAll()
    }
}

// MARK: - Context Menu Payload Container

private final class BookmarkContextPayload: NSObject {
    let bookmark: ImportedBookmark?
    let folder: BookmarkBarFolder?
    let folderPath: [String]?
    let displayMode: BookmarksBarDisplayMode?

    init(
        bookmark: ImportedBookmark? = nil,
        folder: BookmarkBarFolder? = nil,
        folderPath: [String]? = nil,
        displayMode: BookmarksBarDisplayMode? = nil
    ) {
        self.bookmark = bookmark
        self.folder = folder
        self.folderPath = folderPath
        self.displayMode = displayMode
        super.init()
    }
}

// MARK: - Right-Click-Aware Bar Container

@MainActor
private final class BookmarksBarContainerView: NSView {
    var contextMenuProvider: (() -> NSMenu)?
    weak var dragTargetDelegate: BookmarksBarView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([BookmarksBarView.bookmarkDragPasteboardType, .URL, .string])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuProvider?()
    }

    override func rightMouseDown(with event: NSEvent) {
        if let menu = contextMenuProvider?() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        super.rightMouseDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), let menu = contextMenuProvider?() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        super.mouseDown(with: event)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let point = convert(sender.draggingLocation, from: nil)
        return dragTargetDelegate?.handleDragUpdated(inContainerPoint: point, pasteboard: sender.draggingPasteboard) ?? []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let point = convert(sender.draggingLocation, from: nil)
        return dragTargetDelegate?.handleDragUpdated(inContainerPoint: point, pasteboard: sender.draggingPasteboard) ?? []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        dragTargetDelegate?.handleDragExited()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let point = convert(sender.draggingLocation, from: nil)
        return dragTargetDelegate?.handlePerformDrop(atContainerPoint: point, pasteboard: sender.draggingPasteboard) ?? false
    }
}

// MARK: - Common Bar Item Protocol

@MainActor
private protocol BookmarkBarControlView: NSView {
    var preferredWidth: CGFloat { get }
    func refreshAppearanceColors()
}

// MARK: - Dynamic Brave-Aligned Bookmarks Bar Palette

private enum BookmarksBarPalette {
    private static func dynamic(dark: NSColor, light: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark ? dark : light
        }
    }

    /// Matches Layer 2 toolbar background: Dark `#282A30`, Light `#FFFFFF`.
    static let barBackground = dynamic(
        dark: NSColor(srgbRed: 0x28 / 255.0, green: 0x2A / 255.0, blue: 0x30 / 255.0, alpha: 1.0),
        light: NSColor.white
    )

    static let bottomSeparator = dynamic(
        dark: NSColor.white.withAlphaComponent(0.07),
        light: NSColor.black.withAlphaComponent(0.08)
    )

    static let verticalDivider = dynamic(
        dark: NSColor.white.withAlphaComponent(0.14),
        light: NSColor.black.withAlphaComponent(0.14)
    )

    static let secondaryIcon = dynamic(
        dark: NSColor(srgbRed: 0xB5 / 255.0, green: 0xB8 / 255.0, blue: 0xC2 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x5F / 255.0, green: 0x63 / 255.0, blue: 0x68 / 255.0, alpha: 1.0)
    )

    static let folderIcon = dynamic(
        dark: NSColor(srgbRed: 0xC4 / 255.0, green: 0xC8 / 255.0, blue: 0xD4 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x52 / 255.0, green: 0x57 / 255.0, blue: 0x60 / 255.0, alpha: 1.0)
    )

    static let promptText = dynamic(
        dark: NSColor(srgbRed: 0xC8 / 255.0, green: 0xCB / 255.0, blue: 0xD4 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x4B / 255.0, green: 0x4F / 255.0, blue: 0x58 / 255.0, alpha: 1.0)
    )

    static let importLinkText = dynamic(
        dark: NSColor(srgbRed: 0x95 / 255.0, green: 0xA2 / 255.0, blue: 0xFF / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x4C / 255.0, green: 0x54 / 255.0, blue: 0xD2 / 255.0, alpha: 1.0)
    )

    static let importLinkHoverText = dynamic(
        dark: NSColor(srgbRed: 0xB4 / 255.0, green: 0xBD / 255.0, blue: 0xFF / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x39 / 255.0, green: 0x41 / 255.0, blue: 0xB8 / 255.0, alpha: 1.0)
    )

    static let itemText = dynamic(
        dark: NSColor(srgbRed: 0xE3 / 255.0, green: 0xE5 / 255.0, blue: 0xEC / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x20 / 255.0, green: 0x21 / 255.0, blue: 0x24 / 255.0, alpha: 1.0)
    )

    static let itemHoverBackground = dynamic(
        dark: NSColor.white.withAlphaComponent(0.10),
        light: NSColor.black.withAlphaComponent(0.06)
    )

    static let tooltipBackground = dynamic(
        dark: NSColor(srgbRed: 0x24 / 255.0, green: 0x26 / 255.0, blue: 0x2D / 255.0, alpha: 0.98),
        light: NSColor(srgbRed: 0xFF / 255.0, green: 0xFF / 255.0, blue: 0xFF / 255.0, alpha: 0.98)
    )

    static let tooltipBorder = dynamic(
        dark: NSColor.white.withAlphaComponent(0.14),
        light: NSColor.black.withAlphaComponent(0.12)
    )

    static let tooltipTitleText = dynamic(
        dark: NSColor(srgbRed: 0xF1 / 255.0, green: 0xF3 / 255.0, blue: 0xF8 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x1D / 255.0, green: 0x1F / 255.0, blue: 0x24 / 255.0, alpha: 1.0)
    )

    static let tooltipURLText = dynamic(
        dark: NSColor(srgbRed: 0xA2 / 255.0, green: 0xA8 / 255.0, blue: 0xB8 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x5F / 255.0, green: 0x63 / 255.0, blue: 0x68 / 255.0, alpha: 1.0)
    )
}

// MARK: - Underlined Empty-State Import Link Button

@MainActor
private final class UnderlinedImportLinkButton: NSButton {
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var linkLabel = "匯入書籤…"

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        bezelStyle = .inline
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(label: String, target: AnyObject, action: Selector) {
        linkLabel = label
        self.target = target
        self.action = action
        refreshAppearanceColors()
    }

    func refreshAppearanceColors() {
        let color = isHovered ? BookmarksBarPalette.importLinkHoverText : BookmarksBarPalette.importLinkText
        attributedTitle = NSAttributedString(
            string: linkLabel,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: color,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .underlineColor: color,
            ]
        )
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearanceColors()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearanceColors()
    }
}

// MARK: - Right-Side Overflow (`»`) Button

@MainActor
private final class OverflowChevronButton: NSButton {
    private var trackingArea: NSTrackingArea?
    private var isHovered = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        isBordered = false
        imagePosition = .imageOnly
        image = NSImage(
            systemSymbolName: "chevron.right.2",
            accessibilityDescription: "更多書籤"
        )?.withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        toolTip = "更多書籤"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(target: AnyObject, action: Selector) {
        self.target = target
        self.action = action
        refreshAppearanceColors()
    }

    func refreshAppearanceColors() {
        contentTintColor = BookmarksBarPalette.secondaryIcon
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = self.isHovered
                ? BookmarksBarPalette.itemHoverBackground.cgColor
                : NSColor.clear.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearanceColors()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearanceColors()
    }
}

// MARK: - Rounded Pill Bookmark Folder Button

@MainActor
private final class BookmarkFolderButton: NSButton, BookmarkBarControlView, NSDraggingSource {
    private static let maxButtonWidth: CGFloat = 160

    let folder: BookmarkBarFolder
    var contextMenuProvider: (() -> NSMenu)?
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isDropTargeted = false

    init(folder: BookmarkBarFolder, index: Int, accessibilityID: String? = nil) {
        self.folder = folder
        super.init(frame: .zero)
        tag = index
        wantsLayer = true
        layer?.cornerRadius = 12
        isBordered = false
        imagePosition = .imageLeading
        imageScaling = .scaleProportionallyDown
        image = BookmarksBarView.makeFolderSymbolImage()
        lineBreakMode = .byTruncatingTail
        toolTip = folder.name
        setAccessibilityIdentifier(accessibilityID ?? "prism.bookmarksBar.folder.\(index)")
        refreshAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    var preferredWidth: CGFloat {
        let titleSize = (attributedTitle.size().width).rounded(.up)
        // Leading pad (7) + folder icon (16) + gap (6) + title + trailing pad (9)
        return min(Self.maxButtonWidth, max(46, titleSize + 38))
    }

    func setDropTargeted(_ targeted: Bool) {
        guard isDropTargeted != targeted else { return }
        isDropTargeted = targeted
        refreshAppearanceColors()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuProvider?()
    }

    override func rightMouseDown(with event: NSEvent) {
        if let menu = contextMenuProvider?() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        super.rightMouseDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), let menu = contextMenuProvider?() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        guard tag >= 0, let window else {
            super.mouseDown(with: event)
            return
        }
        let startPoint = event.locationInWindow
        var didStartDrag = false
        while let nextEvent = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if nextEvent.type == .leftMouseUp {
                break
            }
            let dx = nextEvent.locationInWindow.x - startPoint.x
            let dy = nextEvent.locationInWindow.y - startPoint.y
            if hypot(dx, dy) >= 4.0 {
                didStartDrag = true
                let payload = BookmarkDragPayload(kind: .folder, url: nil, folderPath: folder.path)
                let item = payload.makeDraggingItem(from: self)
                beginDraggingSession(with: [item], event: event, source: self)
                break
            }
        }
        if !didStartDrag, let action {
            sendAction(action, to: target)
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .move
    }

    func refreshAppearanceColors() {
        contentTintColor = BookmarksBarPalette.folderIcon
        attributedTitle = NSAttributedString(
            string: " \(folder.name)",
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .regular),
                .foregroundColor: BookmarksBarPalette.itemText,
            ]
        )
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if self.isDropTargeted {
                self.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.24).cgColor
                self.layer?.borderWidth = 1.5
                self.layer?.borderColor = NSColor.controlAccentColor.cgColor
            } else {
                self.layer?.borderWidth = 0
                self.layer?.borderColor = nil
                self.layer?.backgroundColor = self.isHovered
                    ? BookmarksBarPalette.itemHoverBackground.cgColor
                    : NSColor.clear.cgColor
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearanceColors()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearanceColors()
    }
}

// MARK: - Rounded Pill Bookmark Button (Real Favicon + Compact Icon-Only Support + Right-Click Context Menu)

@MainActor
private final class BookmarkItemButton: NSButton, BookmarkBarControlView, NSDraggingSource {
    private static let maxButtonWidth: CGFloat = 172
    private static let compactIconOnlyWidth: CGFloat = BookmarksBarView.compactIconOnlyButtonWidth

    let bookmark: ImportedBookmark
    var contextMenuProvider: (() -> NSMenu)?
    var onHoverEntered: ((BookmarkItemButton) -> Void)?
    var onHoverExited: ((BookmarkItemButton) -> Void)?
    var onDismissTooltip: (() -> Void)?
    private let displayLabel: String
    private let onPreferredWidthChanged: (() -> Void)?
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private(set) var hasRealFavicon = false

    init(
        bookmark: ImportedBookmark,
        index: Int,
        faviconCache: FaviconCache,
        onPreferredWidthChanged: (() -> Void)? = nil
    ) {
        self.bookmark = bookmark
        let tooltipContent = BookmarksBarView.hoverTooltipContent(for: bookmark)
        self.displayLabel = tooltipContent.title
        self.onPreferredWidthChanged = onPreferredWidthChanged
        super.init(frame: .zero)
        tag = index
        wantsLayer = true
        layer?.cornerRadius = 12
        isBordered = false
        imageScaling = .scaleProportionallyDown
        lineBreakMode = .byTruncatingTail
        toolTip = "\(tooltipContent.title)\n\(tooltipContent.url)"
        setAccessibilityIdentifier("prism.bookmarksBar.item.\(index)")

        if let cached = faviconCache.cachedFavicon(
            forPageURL: bookmark.url,
            explicitIconURL: bookmark.faviconURL
        ) {
            applyRealFavicon(cached)
        } else {
            applyFallbackIcon()
            faviconCache.loadFavicon(
                forPageURL: bookmark.url,
                explicitIconURL: bookmark.faviconURL
            ) { [weak self] loadedImage in
                guard let self, let loadedImage else { return }
                let widthBefore = self.preferredWidth
                self.applyRealFavicon(loadedImage)
                if self.preferredWidth != widthBefore {
                    self.onPreferredWidthChanged?()
                }
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Always renders as a compact 28×24 Brave-proportioned icon-only pill whenever the bookmark's
    /// name was left blank (`bookmark.isIconOnly == true`).
    private var rendersCompactIconOnly: Bool {
        bookmark.isIconOnly
    }

    func refreshFaviconIfAvailable(
        from faviconCache: FaviconCache,
        explicitIconURLOverride: String? = nil
    ) {
        let iconURL = explicitIconURLOverride ?? bookmark.faviconURL
        if let resolved = faviconCache.cachedFavicon(
            forPageURL: bookmark.url,
            explicitIconURL: iconURL
        ) {
            applyRealFavicon(resolved)
        }
    }

    var preferredWidth: CGFloat {
        if rendersCompactIconOnly {
            return Self.compactIconOnlyWidth
        }
        let titleWidth = (attributedTitle.size().width).rounded(.up)
        // Leading pad (7) + favicon (16) + gap (6) + title + trailing pad (9)
        return min(Self.maxButtonWidth, max(50, titleWidth + 38))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuProvider?()
    }

    override func rightMouseDown(with event: NSEvent) {
        onDismissTooltip?()
        if let menu = contextMenuProvider?() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        super.rightMouseDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        onDismissTooltip?()
        if event.modifierFlags.contains(.control), let menu = contextMenuProvider?() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        guard let window else {
            super.mouseDown(with: event)
            return
        }
        let startPoint = event.locationInWindow
        var didStartDrag = false
        while let nextEvent = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if nextEvent.type == .leftMouseUp {
                break
            }
            let dx = nextEvent.locationInWindow.x - startPoint.x
            let dy = nextEvent.locationInWindow.y - startPoint.y
            if hypot(dx, dy) >= 4.0 {
                didStartDrag = true
                isHovered = false
                refreshAppearanceColors()
                onDismissTooltip?()
                let payload = BookmarkDragPayload(kind: .bookmark, url: bookmark.url, folderPath: bookmark.folderPath)
                let item = payload.makeDraggingItem(from: self)
                beginDraggingSession(with: [item], event: event, source: self)
                break
            }
        }
        if !didStartDrag, let action {
            sendAction(action, to: target)
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .move
    }

    private func applyRealFavicon(_ favicon: NSImage) {
        let icon = (favicon.copy() as? NSImage) ?? favicon
        icon.size = NSSize(width: 16, height: 16)
        icon.isTemplate = false
        hasRealFavicon = true
        image = icon
        contentTintColor = nil
        refreshAppearanceColors()
    }

    private func applyFallbackIcon() {
        hasRealFavicon = false
        image = BookmarksBarView.makeDefaultBookmarkIcon(for: bookmark.url)
        refreshAppearanceColors()
    }

    func refreshAppearanceColors() {
        contentTintColor = hasRealFavicon ? nil : BookmarksBarPalette.secondaryIcon

        if rendersCompactIconOnly {
            imagePosition = .imageOnly
            attributedTitle = NSAttributedString(string: "")
        } else {
            imagePosition = .imageLeading
            attributedTitle = NSAttributedString(
                string: " \(displayLabel)",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12, weight: .regular),
                    .foregroundColor: BookmarksBarPalette.itemText,
                ]
            )
        }

        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = self.isHovered
                ? BookmarksBarPalette.itemHoverBackground.cgColor
                : NSColor.clear.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            isHovered = false
            onHoverExited?(self)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearanceColors()
        onHoverEntered?(self)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearanceColors()
        onHoverExited?(self)
    }
}

// MARK: - Native Non-Activating Bookmark Hover Tooltip Panel & Controller

/// Manages a pure native AppKit non-activating borderless `NSPanel` hover tooltip for bookmarks
/// on `BookmarksBarView`, ensuring reliable display above Live CEF child windows with zero focus theft.
@MainActor
public final class BookmarkHoverTooltipController {
    public nonisolated static let defaultShowDelay: TimeInterval = 0.28
    public nonisolated static let defaultAdjacentHandoffWindow: TimeInterval = 0.15
    public nonisolated static let maxTooltipWidth: CGFloat = 380
    public nonisolated static let minTooltipWidth: CGFloat = 96
    public nonisolated static let verticalGap: CGFloat = 6
    public nonisolated static let screenEdgeMargin: CGFloat = 8

    public let notificationCenter: NotificationCenter
    /// Delay before presenting the hover tooltip when entering a bookmark from idle state.
    public var showDelay: TimeInterval
    /// Short grace interval allowing seamless zero-delay updates when gliding across the 4pt gap
    /// between adjacent bookmark pills after `mouseExited` immediately hides the previous bubble.
    public var adjacentHandoffWindow: TimeInterval

    public private(set) var isShown: Bool = false
    public private(set) var isScheduled: Bool = false
    public private(set) var currentBookmark: ImportedBookmark?
    public private(set) var currentTitle: String?
    public private(set) var currentURL: String?
    public private(set) var currentFrame: NSRect = .zero

    /// Underlying borderless non-activating `NSPanel` (lazily created and reused across bookmark switches).
    public var panel: NSPanel? { tooltipPanel }
    /// Rendered first-line website title inside the tooltip card.
    public var renderedTitleString: String? { isShown ? cardView.titleText : nil }
    /// Rendered second-line website URL inside the tooltip card.
    public var renderedURLString: String? { isShown ? cardView.urlText : nil }
    /// Font used for the first-line website title (12pt bold).
    public var titleFont: NSFont? { cardView.titleFont }
    /// Font used for the second-line URL (11pt regular).
    public var urlFont: NSFont? { cardView.urlFont }
    /// Line cap enforced on the URL label to protect against excessively long tracking URLs.
    public var urlMaximumNumberOfLines: Int { cardView.urlMaxLines }

    private var tooltipPanel: BookmarkHoverTooltipPanel?
    private let cardView = BookmarkHoverTooltipCardView()
    private weak var activeAnchorView: NSView?
    private weak var pendingAnchorView: NSView?
    private weak var observedHostWindow: NSWindow?
    private var scheduleGeneration: UInt64 = 0
    private var lastMouseExitDismissalUptime: TimeInterval?
    private let resourceBox = BookmarkHoverTooltipResourceBox()

    public init(
        notificationCenter: NotificationCenter = .default,
        showDelay: TimeInterval = BookmarkHoverTooltipController.defaultShowDelay,
        adjacentHandoffWindow: TimeInterval = BookmarkHoverTooltipController.defaultAdjacentHandoffWindow
    ) {
        self.notificationCenter = notificationCenter
        self.showDelay = showDelay
        self.adjacentHandoffWindow = adjacentHandoffWindow
    }

    /// Computes the screen-clamped tooltip frame anchored directly below `anchorRectInScreen`
    /// (flipping above the anchor if the bottom edge would exceed `visibleScreenFrame`).
    public nonisolated static func computeTooltipFrame(
        anchorRectInScreen: NSRect,
        tooltipSize: NSSize,
        visibleScreenFrame: NSRect
    ) -> NSRect {
        let maxUsableWidth = max(1, visibleScreenFrame.width - screenEdgeMargin * 2)
        let maxUsableHeight = max(1, visibleScreenFrame.height - screenEdgeMargin * 2)
        let width = min(ceil(tooltipSize.width), floor(maxUsableWidth))
        let height = min(ceil(tooltipSize.height), floor(maxUsableHeight))

        var originX = anchorRectInScreen.minX
        let maxOriginX = visibleScreenFrame.maxX - screenEdgeMargin - width
        let minOriginX = visibleScreenFrame.minX + screenEdgeMargin
        if originX > maxOriginX {
            originX = maxOriginX
        }
        if originX < minOriginX {
            originX = minOriginX
        }

        let belowY = anchorRectInScreen.minY - verticalGap - height
        let minOriginY = visibleScreenFrame.minY + screenEdgeMargin
        let maxOriginY = visibleScreenFrame.maxY - screenEdgeMargin - height
        var originY = belowY
        if originY < minOriginY {
            let aboveY = anchorRectInScreen.maxY + verticalGap
            if aboveY <= maxOriginY {
                originY = aboveY
            } else {
                originY = max(minOriginY, min(maxOriginY, originY))
            }
        } else if originY > maxOriginY {
            originY = maxOriginY
        }

        return NSRect(x: floor(originX), y: floor(originY), width: width, height: height)
    }

    /// Schedules presentation for `bookmark` anchored to `anchorView`.
    /// When already visible or gliding from an adjacent bookmark within `adjacentHandoffWindow`,
    /// updates the reused panel immediately without flicker.
    public func scheduleShow(for bookmark: ImportedBookmark, anchoredTo anchorView: NSView) {
        guard let hostWindow = anchorView.window, !anchorView.isHiddenOrHasHiddenAncestor else {
            hide(preserveHandoffWindow: false)
            return
        }

        scheduleGeneration &+= 1
        resourceBox.replacePendingWorkItem(nil)

        let withinAdjacentHandoff: Bool
        if let lastDismiss = lastMouseExitDismissalUptime, adjacentHandoffWindow > 0 {
            withinAdjacentHandoff = (ProcessInfo.processInfo.systemUptime - lastDismiss) <= adjacentHandoffWindow
        } else {
            withinAdjacentHandoff = false
        }

        if isShown || showDelay <= 0 || withinAdjacentHandoff {
            presentNow(for: bookmark, anchoredTo: anchorView)
            return
        }

        pendingAnchorView = anchorView
        isScheduled = true
        installDismissLifecycleObservers(for: hostWindow)
        let expectedGeneration = scheduleGeneration
        let delay = showDelay
        let workItem = DispatchWorkItem { [weak self, weak anchorView] in
            MainActor.assumeIsolated {
                guard let self,
                      self.scheduleGeneration == expectedGeneration,
                      let anchorView
                else {
                    return
                }
                self.presentNow(for: bookmark, anchoredTo: anchorView)
            }
        }
        resourceBox.replacePendingWorkItem(workItem)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    /// Immediately presents or updates the hover tooltip without waiting for `showDelay`.
    public func showImmediately(for bookmark: ImportedBookmark, anchoredTo anchorView: NSView) {
        scheduleGeneration &+= 1
        resourceBox.replacePendingWorkItem(nil)
        presentNow(for: bookmark, anchoredTo: anchorView)
    }

    /// Handles a `mouseExited` event from a specific bookmark button.
    /// Ignores stale exit events if the cursor has already entered a newer adjacent bookmark.
    public func handleMouseExited(from anchorView: NSView) {
        let matchesActive = (activeAnchorView === anchorView)
        let matchesPending = (pendingAnchorView === anchorView)
        guard matchesActive || matchesPending else { return }
        hide(preserveHandoffWindow: isShown && matchesActive)
    }

    /// Immediately cancels any pending show timer and hides the floating tooltip panel.
    public func hide(preserveHandoffWindow: Bool = false) {
        let wasShown = isShown
        scheduleGeneration &+= 1
        resourceBox.tearDownAll()

        if preserveHandoffWindow && wasShown {
            lastMouseExitDismissalUptime = ProcessInfo.processInfo.systemUptime
        } else {
            lastMouseExitDismissalUptime = nil
        }

        tooltipPanel?.orderOut(nil)
        isShown = false
        isScheduled = false
        activeAnchorView = nil
        pendingAnchorView = nil
        observedHostWindow = nil
        currentBookmark = nil
        currentTitle = nil
        currentURL = nil
        currentFrame = .zero
    }

    /// Synchronizes tooltip card colors when the host window's effective appearance changes.
    public func refreshAppearance(from appearance: NSAppearance?) {
        guard let appearance else { return }
        tooltipPanel?.appearance = appearance
        cardView.refreshAppearanceColors()
    }

    /// Reconciles visibility and positioning after `BookmarksBarView` relayouts (e.g., item overflowed).
    public func reconcileAnchorAfterLayout() {
        if isScheduled {
            guard let pending = pendingAnchorView,
                  pending.window != nil,
                  !pending.isHiddenOrHasHiddenAncestor
            else {
                hide(preserveHandoffWindow: false)
                return
            }
        }
        guard isShown else { return }
        guard let anchor = activeAnchorView,
              let hostWindow = anchor.window,
              !anchor.isHiddenOrHasHiddenAncestor,
              let panel = tooltipPanel
        else {
            hide(preserveHandoffWindow: false)
            return
        }

        let anchorInWindow = anchor.convert(anchor.bounds, to: nil)
        let anchorInScreen = hostWindow.convertToScreen(anchorInWindow)
        let screenFrame = hostWindow.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let updatedFrame = Self.computeTooltipFrame(
            anchorRectInScreen: anchorInScreen,
            tooltipSize: cardView.frame.size,
            visibleScreenFrame: screenFrame
        )
        if updatedFrame != currentFrame {
            currentFrame = updatedFrame
            panel.setFrame(updatedFrame, display: true)
        }
    }

    private func presentNow(for bookmark: ImportedBookmark, anchoredTo anchorView: NSView) {
        guard let hostWindow = anchorView.window, !anchorView.isHiddenOrHasHiddenAncestor else {
            hide(preserveHandoffWindow: false)
            return
        }

        isScheduled = false
        pendingAnchorView = nil
        lastMouseExitDismissalUptime = nil

        let content = BookmarksBarView.hoverTooltipContent(for: bookmark)
        let panel = ensurePanel()
        panel.appearance = hostWindow.effectiveAppearance

        let tooltipSize = cardView.configure(title: content.title, url: content.url)
        cardView.refreshAppearanceColors()

        let anchorInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let anchorInScreen = hostWindow.convertToScreen(anchorInWindow)
        let screenFrame = hostWindow.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let targetFrame = Self.computeTooltipFrame(
            anchorRectInScreen: anchorInScreen,
            tooltipSize: tooltipSize,
            visibleScreenFrame: screenFrame
        )

        panel.level = .popUpMenu
        panel.setFrame(targetFrame, display: true)
        panel.orderFront(nil)

        activeAnchorView = anchorView
        currentBookmark = bookmark
        currentTitle = content.title
        currentURL = content.url
        currentFrame = targetFrame
        isShown = true

        installDismissLifecycleObservers(for: hostWindow)
    }

    private func ensurePanel() -> BookmarkHoverTooltipPanel {
        if let existing = tooltipPanel {
            return existing
        }
        let created = BookmarkHoverTooltipPanel(contentRect: NSRect(x: 0, y: 0, width: 160, height: 46))
        created.contentView = cardView
        tooltipPanel = created
        return created
    }

    private func installDismissLifecycleObservers(for hostWindow: NSWindow) {
        if observedHostWindow === hostWindow {
            return
        }
        resourceBox.removeAllObservers()
        observedHostWindow = hostWindow

        var centers: [NotificationCenter] = [NotificationCenter.default]
        if notificationCenter !== NotificationCenter.default {
            centers.append(notificationCenter)
        }

        let windowDismissNotifications: [Notification.Name] = [
            NSWindow.willCloseNotification,
            NSWindow.willMiniaturizeNotification,
            NSWindow.didResizeNotification,
            NSWindow.didMoveNotification,
        ]

        for center in centers {
            for name in windowDismissNotifications {
                let token = center.addObserver(
                    forName: name,
                    object: hostWindow,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.hide(preserveHandoffWindow: false)
                    }
                }
                resourceBox.addObserver(token: token, center: center)
            }

            let resignActiveToken = center.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.hide(preserveHandoffWindow: false)
                }
            }
            resourceBox.addObserver(token: resignActiveToken, center: center)
        }

        let localMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown]
        ) { [weak self] event in
            guard Thread.isMainThread else { return event }
            MainActor.assumeIsolated {
                self?.hide(preserveHandoffWindow: false)
            }
            return event
        }
        resourceBox.replaceEventMonitor(localMonitor)
    }
}

@MainActor
private final class BookmarkHoverTooltipPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        animationBehavior = .none
        ignoresMouseEvents = true
        hidesOnDeactivate = true
        level = .popUpMenu
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.transient, .ignoresCycle, .moveToActiveSpace, .fullScreenAuxiliary]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class BookmarkHoverTooltipCardView: NSView {
    private static let horizontalPadding: CGFloat = 10
    private static let verticalPadding: CGFloat = 7
    private static let lineSpacing: CGFloat = 2
    private static let maxMeasurementCharacters = 256

    override var isFlipped: Bool { true }

    private let titleLabel = NSTextField(labelWithString: "")
    private let urlLabel = NSTextField(labelWithString: "")

    var titleText: String { titleLabel.stringValue }
    var urlText: String { urlLabel.stringValue }
    var titleFont: NSFont? { titleLabel.font }
    var urlFont: NSFont? { urlLabel.font }
    var urlMaxLines: Int { urlLabel.maximumNumberOfLines }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.masksToBounds = true

        titleLabel.font = .systemFont(ofSize: 12, weight: .bold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.usesSingleLineMode = true
        titleLabel.cell?.truncatesLastVisibleLine = true
        titleLabel.setAccessibilityIdentifier("prism.bookmarksBar.hoverTooltip.title")

        urlLabel.font = .systemFont(ofSize: 11, weight: .regular)
        urlLabel.lineBreakMode = .byTruncatingTail
        urlLabel.maximumNumberOfLines = 1
        urlLabel.usesSingleLineMode = true
        urlLabel.cell?.truncatesLastVisibleLine = true
        urlLabel.setAccessibilityIdentifier("prism.bookmarksBar.hoverTooltip.url")

        addSubview(titleLabel)
        addSubview(urlLabel)
        refreshAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(title: String, url: String) -> NSSize {
        titleLabel.stringValue = title
        urlLabel.stringValue = url

        let titleFont = titleLabel.font ?? .systemFont(ofSize: 12, weight: .bold)
        let urlFont = urlLabel.font ?? .systemFont(ofSize: 11, weight: .regular)

        let measurableTitle = title.count > Self.maxMeasurementCharacters
            ? String(title.prefix(Self.maxMeasurementCharacters))
            : title
        let measurableURL = url.count > Self.maxMeasurementCharacters
            ? String(url.prefix(Self.maxMeasurementCharacters))
            : url

        let titleSize = (measurableTitle as NSString).size(withAttributes: [.font: titleFont])
        let urlSize = (measurableURL as NSString).size(withAttributes: [.font: urlFont])

        let minContentWidth = BookmarkHoverTooltipController.minTooltipWidth - Self.horizontalPadding * 2
        let maxContentWidth = BookmarkHoverTooltipController.maxTooltipWidth - Self.horizontalPadding * 2
        let naturalContentWidth = ceil(max(titleSize.width, urlSize.width)) + 4
        let contentWidth = min(maxContentWidth, max(minContentWidth, naturalContentWidth))

        let titleHeight = max(15, ceil(titleSize.height))
        let urlHeight = max(14, ceil(urlSize.height))

        let cardWidth = contentWidth + Self.horizontalPadding * 2
        let cardHeight = Self.verticalPadding + titleHeight + Self.lineSpacing + urlHeight + Self.verticalPadding

        let cardSize = NSSize(width: cardWidth, height: cardHeight)
        frame = NSRect(origin: .zero, size: cardSize)
        titleLabel.frame = NSRect(
            x: Self.horizontalPadding,
            y: Self.verticalPadding,
            width: contentWidth,
            height: titleHeight
        )
        urlLabel.frame = NSRect(
            x: Self.horizontalPadding,
            y: Self.verticalPadding + titleHeight + Self.lineSpacing,
            width: contentWidth,
            height: urlHeight
        )
        return cardSize
    }

    func refreshAppearanceColors() {
        titleLabel.textColor = BookmarksBarPalette.tooltipTitleText
        urlLabel.textColor = BookmarksBarPalette.tooltipURLText
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = BookmarksBarPalette.tooltipBackground.cgColor
            self.layer?.borderColor = BookmarksBarPalette.tooltipBorder.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors()
    }
}

private final class BookmarkHoverTooltipResourceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var pendingWorkItem: DispatchWorkItem?
    private var observers: [(token: NSObjectProtocol, center: NotificationCenter)] = []
    private var eventMonitor: Any?

    func replacePendingWorkItem(_ item: DispatchWorkItem?) {
        lock.lock()
        let previous = pendingWorkItem
        pendingWorkItem = item
        lock.unlock()
        previous?.cancel()
    }

    func addObserver(token: NSObjectProtocol, center: NotificationCenter) {
        lock.lock()
        observers.append((token, center))
        lock.unlock()
    }

    func removeAllObservers() {
        lock.lock()
        let snapshot = observers
        observers.removeAll()
        lock.unlock()
        for entry in snapshot {
            entry.center.removeObserver(entry.token)
        }
    }

    func replaceEventMonitor(_ monitor: Any?) {
        lock.lock()
        let previous = eventMonitor
        eventMonitor = monitor
        lock.unlock()
        if let previous {
            NSEvent.removeMonitor(previous)
        }
    }

    func tearDownAll() {
        replacePendingWorkItem(nil)
        removeAllObservers()
        replaceEventMonitor(nil)
    }

    deinit {
        tearDownAll()
    }
}
