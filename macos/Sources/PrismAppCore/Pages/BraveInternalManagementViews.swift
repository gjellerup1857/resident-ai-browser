import AppKit
import Foundation
import SwiftUI

// MARK: - Download Display Model

/// Immutable UI projection of a local browser download displayed on `prism://downloads`.
public struct DownloadDisplayItem: Identifiable, Sendable, Equatable {
    public let id: UInt32
    public let fileName: String
    public let url: String
    public let fullPath: String
    public let receivedBytes: Int64
    public let totalBytes: Int64
    public let percentComplete: Int
    public let isInProgress: Bool
    public let isComplete: Bool
    public let isCanceled: Bool
    public let startedAt: Date

    public init(
        id: UInt32,
        fileName: String,
        url: String,
        fullPath: String,
        receivedBytes: Int64,
        totalBytes: Int64,
        percentComplete: Int,
        isInProgress: Bool,
        isComplete: Bool,
        isCanceled: Bool,
        startedAt: Date = Date()
    ) {
        self.id = id
        self.fileName = fileName
        self.url = url
        self.fullPath = fullPath
        self.receivedBytes = max(0, receivedBytes)
        self.totalBytes = max(0, totalBytes)
        self.percentComplete = max(0, min(100, percentComplete))
        self.isInProgress = isInProgress
        self.isComplete = isComplete
        self.isCanceled = isCanceled
        self.startedAt = startedAt
    }
}

// MARK: - Shared Brave Nala Internal Page Theme

private struct InternalPageNalaTheme {
    let colorScheme: ColorScheme

    var isDark: Bool { colorScheme == .dark }

    var headerBackground: Color {
        isDark ? Color(nalaHex: 0x17181C) : Color(nalaHex: 0xF8F9FA)
    }

    var canvasBackground: Color {
        isDark ? Color(nalaHex: 0x111215) : Color(nalaHex: 0xF1F3F5)
    }

    var cardBackground: Color {
        isDark ? Color(nalaHex: 0x1C1D22) : Color(nalaHex: 0xFFFFFF)
    }

    var cardBorder: Color {
        isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.08)
    }

    var rowDivider: Color {
        isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.07)
    }

    var accentPeriwinkle: Color {
        isDark ? Color(nalaHex: 0x95A2FF) : Color(nalaHex: 0x4C54D2)
    }

    var accentButtonPurple: Color {
        Color(nalaHex: 0x737ADE)
    }

    var searchFieldBackground: Color {
        isDark ? Color(nalaHex: 0x131418) : Color(nalaHex: 0xFFFFFF)
    }

    var searchFieldBorder: Color {
        isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.15)
    }

    var outlineButtonBorder: Color {
        isDark ? Color.white.opacity(0.24) : Color.black.opacity(0.22)
    }

    var primaryText: Color {
        isDark ? Color.white.opacity(0.92) : Color(nalaHex: 0x1C1E26)
    }

    var secondaryText: Color {
        isDark ? Color.white.opacity(0.60) : Color(nalaHex: 0x5E6472)
    }

    var hoverFill: Color {
        isDark ? Color.white.opacity(0.05) : Color.black.opacity(0.04)
    }

    var destructiveTint: Color {
        Color(nalaHex: 0xFF6B6B)
    }

    var progressTrack: Color {
        isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.08)
    }
}

// MARK: - 1. Native History Management Page (`prism://history`)

/// Pure native SwiftUI History management page rendered inside browser tabs for `prism://history`.
@MainActor
public struct BraveHistoryPageView: View {
    public let entries: [ImportedHistoryEntry]
    public let memoryStore: LocalBrowsingMemoryStore
    public let onOpenURL: (String) -> Void
    public let onDeleteEntry: (ImportedHistoryEntry) -> Void
    public let onOpenClearBrowsingData: () -> Void
    public let onOpenImport: () -> Void
    public let onClearMemory: (() -> Void)?

    @ObservedObject private var localization = BrowserLocalization.shared
    @ObservedObject private var typographyScale = BrowserInterfaceTypographyScale.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var searchQuery: String = ""
    @FocusState private var isSearchFocused: Bool

    private var theme: InternalPageNalaTheme {
        InternalPageNalaTheme(colorScheme: colorScheme)
    }

    public init(
        entries: [ImportedHistoryEntry],
        memoryStore: LocalBrowsingMemoryStore = .shared,
        onOpenURL: @escaping (String) -> Void,
        onDeleteEntry: @escaping (ImportedHistoryEntry) -> Void = { _ in },
        onOpenClearBrowsingData: @escaping () -> Void = {},
        onOpenImport: @escaping () -> Void = {},
        onClearMemory: (() -> Void)? = nil
    ) {
        self.entries = entries
        self.memoryStore = memoryStore
        self.onOpenURL = onOpenURL
        self.onDeleteEntry = onDeleteEntry
        self.onOpenClearBrowsingData = onOpenClearBrowsingData
        self.onOpenImport = onOpenImport
        self.onClearMemory = onClearMemory
    }

    private var sortedFilteredEntries: [ImportedHistoryEntry] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered: [ImportedHistoryEntry]
        if query.isEmpty {
            filtered = entries
        } else {
            filtered = entries.filter { entry in
                entry.title.lowercased().contains(query) || entry.url.lowercased().contains(query)
            }
        }
        return filtered.sorted { lhs, rhs in
            let lDate = lhs.lastVisitedAt ?? .distantPast
            let rDate = rhs.lastVisitedAt ?? .distantPast
            if lDate != rDate {
                return lDate > rDate
            }
            return lhs.visitCount > rhs.visitCount
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            topHeaderBar

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 18) {
                    SemanticHistorySearchSection(
                        store: memoryStore,
                        onOpenURL: onOpenURL,
                        onClearMemory: onClearMemory
                    )

                    HStack(alignment: .center) {
                        Text(localization.t("history.title"))
                            .font(typographyScale.font(size: 17, weight: .bold))
                            .foregroundStyle(theme.primaryText)

                        Text(localization.t("history.count_badge", replacing: ["count": "\(sortedFilteredEntries.count)"]))
                            .font(typographyScale.font(size: 11.5, weight: .medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(theme.accentPeriwinkle.opacity(0.16))
                            .foregroundStyle(theme.accentPeriwinkle)
                            .clipShape(Capsule())

                        Spacer()
                    }

                    if sortedFilteredEntries.isEmpty {
                        emptyHistoryCard
                    } else {
                        InternalNalaCard(theme: theme) {
                            LazyVStack(spacing: 0) {
                                ForEach(Array(sortedFilteredEntries.enumerated()), id: \.offset) { index, entry in
                                    if index > 0 {
                                        InternalNalaDivider(theme: theme)
                                    }
                                    HistoryEntryRow(
                                        entry: entry,
                                        theme: theme,
                                        language: localization.currentLanguage,
                                        onOpen: { onOpenURL(entry.url) },
                                        onDelete: { onDeleteEntry(entry) }
                                    )
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: 780, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 28)
                .padding(.top, 24)
                .padding(.bottom, 36)
            }
            .background(theme.canvasBackground)
        }
        .background(theme.headerBackground)
        .prismDynamicTypography(typographyScale)
        .frame(minWidth: 560, minHeight: 360)
    }

    private var topHeaderBar: some View {
        HStack(spacing: 16) {
            HStack(spacing: 10) {
                InternalPageBrandBadge(symbol: "clock.arrow.circlepath", theme: theme)
                Text(localization.t("history.title"))
                    .font(typographyScale.font(size: 19, weight: .bold))
                    .foregroundStyle(theme.primaryText)
                    .lineLimit(1)
            }

            InternalPageSearchField(
                placeholder: localization.t("history.search_placeholder"),
                text: $searchQuery,
                isFocused: $isSearchFocused,
                theme: theme
            )
            .frame(maxWidth: 420)

            Spacer(minLength: 8)

            HStack(spacing: 10) {
                InternalNalaOutlineButton(
                    title: localization.t("history.import"),
                    theme: theme,
                    action: onOpenImport
                )
                InternalNalaOutlineButton(
                    title: localization.t("history.delete_data"),
                    tint: theme.destructiveTint,
                    theme: theme,
                    action: onOpenClearBrowsingData
                )
            }
        }
        .padding(.horizontal, 24)
        .frame(height: 68)
        .background(theme.headerBackground)
    }

    private var emptyHistoryCard: some View {
        InternalNalaCard(theme: theme) {
            VStack(spacing: 12) {
                Image(systemName: searchQuery.isEmpty ? "clock.arrow.circlepath" : "magnifyingglass")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(theme.secondaryText)

                Text(searchQuery.isEmpty ? localization.t("history.empty") : localization.t("history.no_matches"))
                    .font(typographyScale.font(size: 14, weight: .medium))
                    .foregroundStyle(theme.primaryText)

                HStack(spacing: 10) {
                    if !searchQuery.isEmpty {
                        InternalNalaOutlineButton(title: localization.t("history.clear_search"), theme: theme) {
                            searchQuery = ""
                        }
                    } else {
                        InternalNalaPrimaryButton(
                            title: localization.t("history.import"),
                            theme: theme,
                            action: onOpenImport
                        )
                    }
                }
                .padding(.top, 2)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 34)
            .padding(.horizontal, 24)
        }
    }
}

@MainActor
private struct HistoryEntryRow: View {
    let entry: ImportedHistoryEntry
    let theme: InternalPageNalaTheme
    let language: PrismLanguage
    let onOpen: () -> Void
    let onDelete: () -> Void

    @Environment(\.prismTypographyMetrics) private var typography
    @State private var isHovered = false

    private var displayTitle: String {
        let trimmed = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? AddressBarInputResolver.displayTitle(for: entry.url) : trimmed
    }

    private var hostDomain: String {
        URL(string: entry.url)?.host ?? entry.url
    }

    private var formattedTimestamp: String? {
        guard let date = entry.lastVisitedAt else { return nil }
        return InternalPageFormatters.shortDateTime(for: date, language: language)
    }

    var body: some View {
        HStack(spacing: 14) {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    SiteFaviconBadge(url: entry.url, title: displayTitle, theme: theme)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(displayTitle)
                            .font(typography.font(size: 13.5, weight: .medium))
                            .foregroundStyle(theme.primaryText)
                            .lineLimit(1)

                        HStack(spacing: 8) {
                            Text(hostDomain)
                                .font(typography.font(size: 12))
                                .foregroundStyle(theme.secondaryText)
                                .lineLimit(1)

                            if let formattedTimestamp {
                                Text("•")
                                    .font(typography.font(size: 11))
                                    .foregroundStyle(theme.secondaryText.opacity(0.6))

                                Text(formattedTimestamp)
                                    .font(typography.font(size: 11.5).monospacedDigit())
                                    .foregroundStyle(theme.secondaryText)
                                    .lineLimit(1)
                            }
                        }
                    }

                    Spacer(minLength: 8)

                    Text(PrismL10n.t("history.visit_count", language: language, replacing: ["count": "\(max(1, entry.visitCount))"]))
                        .font(typography.font(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(theme.accentPeriwinkle)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(theme.accentPeriwinkle.opacity(0.14))
                        .clipShape(Capsule())
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isHovered ? theme.destructiveTint : theme.secondaryText)
                    .frame(width: 28, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isHovered ? theme.destructiveTint.opacity(0.12) : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(PrismL10n.t("history.delete_entry_help", language: language))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(isHovered ? theme.hoverFill : Color.clear)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - 2. Native Bookmarks Manager Page (`prism://bookmarks`)

private enum BookmarkRootBucket: String, Hashable {
    case bookmarksBar
    case otherBookmarks
    case mobileBookmarks
    case custom

    var canonicalFolderSegment: String? {
        switch self {
        case .bookmarksBar:
            return "Bookmarks Bar"
        case .otherBookmarks:
            return "Other Bookmarks"
        case .mobileBookmarks:
            return "Mobile Bookmarks"
        case .custom:
            return nil
        }
    }
}

private enum BookmarkFolderFilter: Hashable {
    case all
    case root(BookmarkRootBucket)
    case folder(root: BookmarkRootBucket, relativePath: [String])
}

private struct BookmarkFolderTreeNode: Identifiable, Hashable {
    let id: String
    let root: BookmarkRootBucket
    let name: String
    let relativePath: [String]
    let totalCount: Int
    let children: [BookmarkFolderTreeNode]
}

private struct FlattenedFolderRow: Identifiable {
    let id: String
    let node: BookmarkFolderTreeNode
    let depth: Int
    let hasChildren: Bool
}

private struct NormalizedBookmarkLocation {
    let root: BookmarkRootBucket
    let relativePath: [String]
}

/// Pure native SwiftUI Bookmarks Manager page rendered inside browser tabs for `prism://bookmarks`.
/// Supports hierarchical `folderPath` tree browsing and real website favicons via `FaviconCache`.
@MainActor
public struct BraveBookmarksPageView: View {
    public let bookmarks: [ImportedBookmark]
    public let onOpenURL: (String) -> Void
    public let onAddBookmark: (String, String, [String]) -> Void
    public let onDeleteBookmark: (ImportedBookmark) -> Void
    public let onOpenImport: () -> Void

    @ObservedObject private var localization = BrowserLocalization.shared
    @ObservedObject private var typographyScale = BrowserInterfaceTypographyScale.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var searchQuery: String = ""
    @State private var selectedFilter: BookmarkFolderFilter = .all
    @State private var collapsedFolderIDs: Set<String> = []
    @State private var newBookmarkTitle: String = ""
    @State private var newBookmarkURL: String = ""
    @State private var addFormError: String?
    @FocusState private var isSearchFocused: Bool

    private var theme: InternalPageNalaTheme {
        InternalPageNalaTheme(colorScheme: colorScheme)
    }

    public init(
        bookmarks: [ImportedBookmark],
        onOpenURL: @escaping (String) -> Void,
        onAddBookmark: @escaping (String, String, [String]) -> Void = { _, _, _ in },
        onDeleteBookmark: @escaping (ImportedBookmark) -> Void = { _ in },
        onOpenImport: @escaping () -> Void = {}
    ) {
        self.bookmarks = bookmarks
        self.onOpenURL = onOpenURL
        self.onAddBookmark = onAddBookmark
        self.onDeleteBookmark = onDeleteBookmark
        self.onOpenImport = onOpenImport
    }

    // MARK: - Folder Tree Construction

    private var bookmarksBarTree: [BookmarkFolderTreeNode] {
        buildFolderTree(for: .bookmarksBar)
    }

    private var otherBookmarksTree: [BookmarkFolderTreeNode] {
        buildFolderTree(for: .otherBookmarks)
    }

    private var mobileBookmarksTree: [BookmarkFolderTreeNode] {
        buildFolderTree(for: .mobileBookmarks)
    }

    private var customRootTree: [BookmarkFolderTreeNode] {
        buildFolderTree(for: .custom)
    }

    private var bookmarksBarCount: Int {
        bookmarks.filter { Self.normalizeLocation(for: $0).root == .bookmarksBar }.count
    }

    private var otherBookmarksCount: Int {
        bookmarks.filter { Self.normalizeLocation(for: $0).root == .otherBookmarks }.count
    }

    private var mobileBookmarksCount: Int {
        bookmarks.filter { Self.normalizeLocation(for: $0).root == .mobileBookmarks }.count
    }

    private var filteredBookmarks: [ImportedBookmark] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return bookmarks.filter { bookmark in
            let loc = Self.normalizeLocation(for: bookmark)
            let matchesFolder: Bool
            switch selectedFilter {
            case .all:
                matchesFolder = true
            case .root(let bucket):
                matchesFolder = (loc.root == bucket)
            case .folder(let bucket, let relativePath):
                matchesFolder = (loc.root == bucket) && Self.path(loc.relativePath, hasPrefix: relativePath)
            }
            guard matchesFolder else { return false }
            guard !query.isEmpty else { return true }
            return bookmark.title.lowercased().contains(query)
                || bookmark.url.lowercased().contains(query)
                || bookmark.folderPath.joined(separator: "/").lowercased().contains(query)
        }
    }

    private var currentFilterTitle: String {
        switch selectedFilter {
        case .all:
            return localization.t("bookmarks.folder.all")
        case .root(.bookmarksBar):
            return localization.t("bookmarks.folder.bar")
        case .root(.otherBookmarks):
            return localization.t("bookmarks.folder.other")
        case .root(.mobileBookmarks):
            return localization.t("bookmarks.folder.mobile")
        case .root(.custom):
            return localization.t("bookmarks.folder.section_folders")
        case .folder(_, let relativePath):
            return relativePath.joined(separator: " / ")
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            topHeaderBar

            HStack(spacing: 0) {
                folderSidebar
                    .frame(width: 256)

                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 18) {
                        addBookmarkCard

                        HStack(spacing: 10) {
                            Text(currentFilterTitle)
                                .font(typographyScale.font(size: 17, weight: .bold))
                                .foregroundStyle(theme.primaryText)
                                .lineLimit(1)

                            Text(localization.t("bookmarks.count_badge", replacing: ["count": "\(filteredBookmarks.count)"]))
                                .font(typographyScale.font(size: 11.5, weight: .medium))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(theme.accentPeriwinkle.opacity(0.16))
                                .foregroundStyle(theme.accentPeriwinkle)
                                .clipShape(Capsule())

                            Spacer()
                        }

                        if filteredBookmarks.isEmpty {
                            emptyBookmarksCard
                        } else {
                            InternalNalaCard(theme: theme) {
                                LazyVStack(spacing: 0) {
                                    ForEach(Array(filteredBookmarks.enumerated()), id: \.offset) { index, bookmark in
                                        if index > 0 {
                                            InternalNalaDivider(theme: theme)
                                        }
                                        BookmarkItemRow(
                                            bookmark: bookmark,
                                            folderTrail: Self.displayFolderTrail(for: bookmark),
                                            theme: theme,
                                            language: localization.currentLanguage,
                                            onOpen: { onOpenURL(bookmark.url) },
                                            onDelete: { onDeleteBookmark(bookmark) }
                                        )
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: 740, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, 28)
                    .padding(.top, 24)
                    .padding(.bottom, 36)
                }
                .background(theme.canvasBackground)
                .clipShape(
                    UnevenRoundedRectangle(
                        topLeadingRadius: 16,
                        bottomLeadingRadius: 0,
                        bottomTrailingRadius: 0,
                        topTrailingRadius: 0,
                        style: .continuous
                    )
                )
            }
        }
        .background(theme.headerBackground)
        .prismDynamicTypography(typographyScale)
        .frame(minWidth: 640, minHeight: 400)
    }

    private var topHeaderBar: some View {
        HStack(spacing: 16) {
            HStack(spacing: 10) {
                InternalPageBrandBadge(symbol: "books.vertical", theme: theme)
                Text(localization.t("bookmarks.title"))
                    .font(typographyScale.font(size: 19, weight: .bold))
                    .foregroundStyle(theme.primaryText)
                    .lineLimit(1)
            }
            .frame(width: 232, alignment: .leading)

            InternalPageSearchField(
                placeholder: localization.t("bookmarks.search_placeholder"),
                text: $searchQuery,
                isFocused: $isSearchFocused,
                theme: theme
            )
            .frame(maxWidth: 420)

            Spacer(minLength: 8)

            InternalNalaPrimaryButton(
                title: localization.t("bookmarks.import"),
                theme: theme,
                action: onOpenImport
            )
        }
        .padding(.horizontal, 24)
        .frame(height: 68)
        .background(theme.headerBackground)
    }

    private var folderSidebar: some View {
        let barNodeID = "root:\(BookmarkRootBucket.bookmarksBar.rawValue)"
        let otherNodeID = "root:\(BookmarkRootBucket.otherBookmarks.rawValue)"
        let mobileNodeID = "root:\(BookmarkRootBucket.mobileBookmarks.rawValue)"

        return ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 2) {
                sidebarRow(
                    symbol: "star",
                    title: localization.t("bookmarks.folder.all"),
                    count: bookmarks.count,
                    depth: 0,
                    isSelected: selectedFilter == .all,
                    expandState: .none,
                    onToggleExpand: nil
                ) {
                    selectedFilter = .all
                }

                // Bookmarks Bar + nested folder subtree
                let barHasChildren = !bookmarksBarTree.isEmpty
                let barExpanded = !collapsedFolderIDs.contains(barNodeID)
                sidebarRow(
                    symbol: "rectangle.topthird.inset.filled",
                    title: localization.t("bookmarks.folder.bar"),
                    count: bookmarksBarCount,
                    depth: 0,
                    isSelected: selectedFilter == .root(.bookmarksBar),
                    expandState: barHasChildren ? (barExpanded ? .expanded : .collapsed) : .none,
                    onToggleExpand: barHasChildren ? { toggleCollapsed(barNodeID) } : nil
                ) {
                    selectedFilter = .root(.bookmarksBar)
                }

                if barHasChildren && barExpanded {
                    ForEach(flatten(nodes: bookmarksBarTree, baseDepth: 1)) { row in
                        treeFolderRow(row)
                    }
                }

                // Other Bookmarks + nested folder subtree
                let otherHasChildren = !otherBookmarksTree.isEmpty
                let otherExpanded = !collapsedFolderIDs.contains(otherNodeID)
                sidebarRow(
                    symbol: "folder",
                    title: localization.t("bookmarks.folder.other"),
                    count: otherBookmarksCount,
                    depth: 0,
                    isSelected: selectedFilter == .root(.otherBookmarks),
                    expandState: otherHasChildren ? (otherExpanded ? .expanded : .collapsed) : .none,
                    onToggleExpand: otherHasChildren ? { toggleCollapsed(otherNodeID) } : nil
                ) {
                    selectedFilter = .root(.otherBookmarks)
                }

                if otherHasChildren && otherExpanded {
                    ForEach(flatten(nodes: otherBookmarksTree, baseDepth: 1)) { row in
                        treeFolderRow(row)
                    }
                }

                // Mobile Bookmarks (shown when present)
                if mobileBookmarksCount > 0 {
                    let mobileHasChildren = !mobileBookmarksTree.isEmpty
                    let mobileExpanded = !collapsedFolderIDs.contains(mobileNodeID)
                    sidebarRow(
                        symbol: "iphone",
                        title: localization.t("bookmarks.folder.mobile"),
                        count: mobileBookmarksCount,
                        depth: 0,
                        isSelected: selectedFilter == .root(.mobileBookmarks),
                        expandState: mobileHasChildren ? (mobileExpanded ? .expanded : .collapsed) : .none,
                        onToggleExpand: mobileHasChildren ? { toggleCollapsed(mobileNodeID) } : nil
                    ) {
                        selectedFilter = .root(.mobileBookmarks)
                    }

                    if mobileHasChildren && mobileExpanded {
                        ForEach(flatten(nodes: mobileBookmarksTree, baseDepth: 1)) { row in
                            treeFolderRow(row)
                        }
                    }
                }

                // Custom top-level imported folders (if any exist outside standard root buckets)
                if !customRootTree.isEmpty {
                    Rectangle()
                        .fill(theme.rowDivider)
                        .frame(height: 1)
                        .padding(.vertical, 10)
                        .padding(.horizontal, 16)

                    Text(localization.t("bookmarks.folder.section_folders"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.secondaryText)
                        .padding(.horizontal, 22)
                        .padding(.bottom, 4)

                    ForEach(flatten(nodes: customRootTree, baseDepth: 0)) { row in
                        treeFolderRow(row)
                    }
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 20)
        }
        .background(theme.headerBackground)
    }

    private enum FolderExpandState {
        case none
        case expanded
        case collapsed
    }

    private func treeFolderRow(_ row: FlattenedFolderRow) -> some View {
        let isExpanded = !collapsedFolderIDs.contains(row.id)
        let targetFilter: BookmarkFolderFilter = .folder(
            root: row.node.root,
            relativePath: row.node.relativePath
        )

        return sidebarRow(
            symbol: row.hasChildren && isExpanded ? "folder.fill" : "folder",
            title: row.node.name,
            count: row.node.totalCount,
            depth: row.depth,
            isSelected: selectedFilter == targetFilter,
            expandState: row.hasChildren ? (isExpanded ? .expanded : .collapsed) : .none,
            onToggleExpand: row.hasChildren ? { toggleCollapsed(row.id) } : nil
        ) {
            selectedFilter = targetFilter
        }
    }

    private func sidebarRow(
        symbol: String,
        title: String,
        count: Int,
        depth: Int,
        isSelected: Bool,
        expandState: FolderExpandState,
        onToggleExpand: (() -> Void)?,
        action: @escaping () -> Void
    ) -> some View {
        let indent = CGFloat(min(depth, 5)) * 14.0

        return HStack(spacing: 0) {
            UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 2.5,
                topTrailingRadius: 2.5,
                style: .continuous
            )
            .fill(isSelected ? theme.accentPeriwinkle : Color.clear)
            .frame(width: 3.5, height: 22)

            HStack(spacing: 6) {
                if let onToggleExpand, expandState != .none {
                    Button(action: onToggleExpand) {
                        Image(systemName: expandState == .expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(theme.secondaryText)
                            .frame(width: 14, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    Spacer()
                        .frame(width: 14)
                }

                Button(action: action) {
                    HStack(spacing: 9) {
                        Image(systemName: symbol)
                            .font(.system(size: 13.5, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? theme.accentPeriwinkle : theme.primaryText.opacity(0.84))
                            .frame(width: 16, alignment: .center)

                        Text(title)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? theme.accentPeriwinkle : theme.primaryText.opacity(0.88))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 4)

                        Text("\(count)")
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(theme.secondaryText)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.leading, 8.5 + indent)
            .padding(.trailing, 14)
        }
        .frame(height: 34)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func toggleCollapsed(_ id: String) {
        if collapsedFolderIDs.contains(id) {
            collapsedFolderIDs.remove(id)
        } else {
            collapsedFolderIDs.insert(id)
        }
    }

    private func flatten(nodes: [BookmarkFolderTreeNode], baseDepth: Int) -> [FlattenedFolderRow] {
        var result: [FlattenedFolderRow] = []
        for node in nodes {
            let hasChildren = !node.children.isEmpty
            result.append(
                FlattenedFolderRow(
                    id: node.id,
                    node: node,
                    depth: baseDepth,
                    hasChildren: hasChildren
                )
            )
            if hasChildren && !collapsedFolderIDs.contains(node.id) {
                result.append(contentsOf: flatten(nodes: node.children, baseDepth: baseDepth + 1))
            }
        }
        return result
    }

    private func buildFolderTree(for bucket: BookmarkRootBucket) -> [BookmarkFolderTreeNode] {
        final class MutableNode {
            let name: String
            let relativePath: [String]
            var totalCount: Int = 0
            var childrenByKey: [String: MutableNode] = [:]

            init(name: String, relativePath: [String]) {
                self.name = name
                self.relativePath = relativePath
            }

            func freeze(bucket: BookmarkRootBucket) -> BookmarkFolderTreeNode {
                let sortedChildren = childrenByKey.values
                    .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                    .map { $0.freeze(bucket: bucket) }
                let id = "\(bucket.rawValue)::\(relativePath.joined(separator: "/"))"
                return BookmarkFolderTreeNode(
                    id: id,
                    root: bucket,
                    name: name,
                    relativePath: relativePath,
                    totalCount: totalCount,
                    children: sortedChildren
                )
            }
        }

        var rootsByKey: [String: MutableNode] = [:]

        for bookmark in bookmarks {
            let loc = Self.normalizeLocation(for: bookmark)
            guard loc.root == bucket, !loc.relativePath.isEmpty else { continue }

            var currentPath: [String] = []
            var currentNode: MutableNode?

            for segment in loc.relativePath {
                currentPath.append(segment)
                let key = segment.lowercased()
                if let parent = currentNode {
                    let child: MutableNode
                    if let existing = parent.childrenByKey[key] {
                        child = existing
                    } else {
                        let created = MutableNode(name: segment, relativePath: currentPath)
                        parent.childrenByKey[key] = created
                        child = created
                    }
                    child.totalCount += 1
                    currentNode = child
                } else {
                    let rootNode: MutableNode
                    if let existing = rootsByKey[key] {
                        rootNode = existing
                    } else {
                        let created = MutableNode(name: segment, relativePath: currentPath)
                        rootsByKey[key] = created
                        rootNode = created
                    }
                    rootNode.totalCount += 1
                    currentNode = rootNode
                }
            }
        }

        return rootsByKey.values
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { $0.freeze(bucket: bucket) }
    }

    private var addBookmarkCard: some View {
        InternalNalaCard(theme: theme) {
            VStack(alignment: .leading, spacing: 12) {
                Text(localization.t("bookmarks.add.heading"))
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(theme.primaryText)

                HStack(spacing: 10) {
                    TextField(localization.t("bookmarks.add.name_placeholder"), text: $newBookmarkTitle)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .foregroundStyle(theme.primaryText)
                        .padding(.horizontal, 11)
                        .frame(height: 34)
                        .background(theme.searchFieldBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(theme.searchFieldBorder, lineWidth: 1)
                        )
                        .onChange(of: newBookmarkTitle) { _, _ in
                            if addFormError != nil { addFormError = nil }
                        }

                    TextField(localization.t("bookmarks.add.url_placeholder"), text: $newBookmarkURL)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .foregroundStyle(theme.primaryText)
                        .padding(.horizontal, 11)
                        .frame(height: 34)
                        .background(theme.searchFieldBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(theme.searchFieldBorder, lineWidth: 1)
                        )
                        .onChange(of: newBookmarkURL) { _, _ in
                            if addFormError != nil { addFormError = nil }
                        }
                        .onSubmit {
                            submitAddBookmark()
                        }

                    InternalNalaPrimaryButton(
                        title: localization.t("bookmarks.add.button"),
                        isDisabled: newBookmarkURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                        theme: theme
                    ) {
                        submitAddBookmark()
                    }
                }

                if let addFormError {
                    HStack(spacing: 8) {
                        Text(addFormError)
                            .font(.system(size: 12))
                            .foregroundStyle(theme.destructiveTint)
                        Spacer()
                        Button {
                            self.addFormError = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(theme.secondaryText)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
        }
    }

    private func submitAddBookmark() {
        let rawURL = newBookmarkURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawURL.isEmpty else {
            addFormError = localization.t("bookmarks.add.error_empty")
            return
        }

        let lower = rawURL.lowercased()
        if lower.hasPrefix("javascript:") || lower.hasPrefix("data:") || lower.hasPrefix("vbscript:") || lower.hasPrefix("file:") {
            addFormError = localization.t("bookmarks.add.error_scheme")
            return
        }

        let normalizedURL: String
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            normalizedURL = rawURL
        } else {
            normalizedURL = "https://\(rawURL)"
        }

        guard let parsed = URL(string: normalizedURL),
              let scheme = parsed.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = parsed.host,
              !host.isEmpty
        else {
            addFormError = localization.t("bookmarks.add.error_invalid")
            return
        }

        let rawTitle = newBookmarkTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTitle = rawTitle.isEmpty ? host : rawTitle
        let folderPath: [String]
        switch selectedFilter {
        case .all, .root(.bookmarksBar):
            folderPath = ["Bookmarks Bar"]
        case .root(.otherBookmarks):
            folderPath = ["Other Bookmarks"]
        case .root(.mobileBookmarks):
            folderPath = ["Mobile Bookmarks"]
        case .root(.custom):
            folderPath = ["Other Bookmarks"]
        case .folder(let bucket, let relativePath):
            if let rootSegment = bucket.canonicalFolderSegment {
                folderPath = [rootSegment] + relativePath
            } else {
                folderPath = relativePath
            }
        }

        addFormError = nil
        onAddBookmark(effectiveTitle, parsed.absoluteString, folderPath)
        newBookmarkTitle = ""
        newBookmarkURL = ""
    }

    private var emptyBookmarksCard: some View {
        InternalNalaCard(theme: theme) {
            VStack(spacing: 12) {
                Image(systemName: searchQuery.isEmpty ? "star" : "magnifyingglass")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(theme.secondaryText)

                Text(searchQuery.isEmpty ? localization.t("bookmarks.empty") : localization.t("bookmarks.no_matches"))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(theme.primaryText)

                if !searchQuery.isEmpty {
                    InternalNalaOutlineButton(title: localization.t("history.clear_search"), theme: theme) {
                        searchQuery = ""
                    }
                    .padding(.top, 2)
                } else {
                    InternalNalaOutlineButton(
                        title: localization.t("bookmarks.import"),
                        theme: theme,
                        action: onOpenImport
                    )
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 34)
            .padding(.horizontal, 24)
        }
    }

    // MARK: - Folder Path Normalization Helpers

    private static func isBookmarksBarRootName(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "bookmarks bar"
            || lower == "bookmark bar"
            || lower == "bookmark_bar"
            || lower == "bookmarksbar"
            || lower == "favorites"
            || lower == "favorites bar"
            || lower == "書籤列"
            || lower == "书签栏"
    }

    private static func isOtherBookmarksRootName(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "other bookmarks"
            || lower == "other"
            || lower == "其他書籤"
            || lower == "其他书签"
    }

    private static func isMobileBookmarksRootName(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "mobile bookmarks"
            || lower == "synced"
            || lower == "行動版書籤"
            || lower == "移动设备书签"
    }

    private static func normalizeLocation(for bookmark: ImportedBookmark) -> NormalizedBookmarkLocation {
        let cleaned = bookmark.folderPath
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard let first = cleaned.first else {
            return NormalizedBookmarkLocation(root: .bookmarksBar, relativePath: [])
        }

        if isBookmarksBarRootName(first) {
            return NormalizedBookmarkLocation(root: .bookmarksBar, relativePath: Array(cleaned.dropFirst()))
        }
        if isOtherBookmarksRootName(first) {
            return NormalizedBookmarkLocation(root: .otherBookmarks, relativePath: Array(cleaned.dropFirst()))
        }
        if isMobileBookmarksRootName(first) {
            return NormalizedBookmarkLocation(root: .mobileBookmarks, relativePath: Array(cleaned.dropFirst()))
        }

        return NormalizedBookmarkLocation(root: .custom, relativePath: cleaned)
    }

    private static func displayFolderTrail(for bookmark: ImportedBookmark) -> String? {
        let loc = normalizeLocation(for: bookmark)
        if !loc.relativePath.isEmpty {
            return loc.relativePath.joined(separator: " / ")
        }
        return nil
    }

    private static func path(_ candidate: [String], hasPrefix prefix: [String]) -> Bool {
        guard candidate.count >= prefix.count else { return false }
        for (lhs, rhs) in zip(candidate, prefix) {
            if lhs.caseInsensitiveCompare(rhs) != .orderedSame {
                return false
            }
        }
        return true
    }
}

@MainActor
private struct BookmarkItemRow: View {
    let bookmark: ImportedBookmark
    let folderTrail: String?
    let theme: InternalPageNalaTheme
    let language: PrismLanguage
    let onOpen: () -> Void
    let onDelete: () -> Void

    @Environment(\.prismTypographyMetrics) private var typography
    @State private var isHovered = false

    private var displayTitle: String {
        let trimmed = bookmark.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? AddressBarInputResolver.displayTitle(for: bookmark.url) : trimmed
    }

    var body: some View {
        HStack(spacing: 14) {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    SiteFaviconBadge(url: bookmark.url, title: displayTitle, theme: theme)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(displayTitle)
                            .font(typography.font(size: 13.5, weight: .medium))
                            .foregroundStyle(theme.primaryText)
                            .lineLimit(1)

                        Text(bookmark.url)
                            .font(typography.font(size: 12))
                            .foregroundStyle(theme.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 8)

                    if let folderTrail, !folderTrail.isEmpty {
                        Text(folderTrail)
                            .font(typography.font(size: 11, weight: .medium))
                            .foregroundStyle(theme.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.head)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(theme.hoverFill)
                            .clipShape(Capsule())
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isHovered ? theme.destructiveTint : theme.secondaryText)
                    .frame(width: 28, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isHovered ? theme.destructiveTint.opacity(0.12) : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(PrismL10n.t("bookmarks.delete_help", language: language))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(isHovered ? theme.hoverFill : Color.clear)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - 3. Native Downloads Management Page (`prism://downloads`)

/// Pure native SwiftUI Downloads management page rendered inside browser tabs for `prism://downloads`.
@MainActor
public struct BraveDownloadsPageView: View {
    public let items: [DownloadDisplayItem]
    public let downloadsDirectoryPath: String
    public let onCancelDownload: (UInt32) -> Void
    public let onRevealInFinder: (String) -> Void
    public let onOpenFile: (String) -> Void
    public let onClearCompleted: () -> Void
    public let onOpenDownloadSettings: () -> Void

    @ObservedObject private var localization = BrowserLocalization.shared
    @ObservedObject private var typographyScale = BrowserInterfaceTypographyScale.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var searchQuery: String = ""
    @FocusState private var isSearchFocused: Bool

    private var theme: InternalPageNalaTheme {
        InternalPageNalaTheme(colorScheme: colorScheme)
    }

    public init(
        items: [DownloadDisplayItem],
        downloadsDirectoryPath: String = "~/Downloads",
        onCancelDownload: @escaping (UInt32) -> Void = { _ in },
        onRevealInFinder: @escaping (String) -> Void = { _ in },
        onOpenFile: @escaping (String) -> Void = { _ in },
        onClearCompleted: @escaping () -> Void = {},
        onOpenDownloadSettings: @escaping () -> Void = {}
    ) {
        self.items = items
        self.downloadsDirectoryPath = downloadsDirectoryPath
        self.onCancelDownload = onCancelDownload
        self.onRevealInFinder = onRevealInFinder
        self.onOpenFile = onOpenFile
        self.onClearCompleted = onClearCompleted
        self.onOpenDownloadSettings = onOpenDownloadSettings
    }

    private var filteredItems: [DownloadDisplayItem] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matching: [DownloadDisplayItem]
        if query.isEmpty {
            matching = items
        } else {
            matching = items.filter { item in
                item.fileName.lowercased().contains(query)
                    || item.url.lowercased().contains(query)
                    || item.fullPath.lowercased().contains(query)
            }
        }
        return matching.sorted { $0.startedAt > $1.startedAt }
    }

    private var hasCompletedOrCanceledItems: Bool {
        items.contains { $0.isComplete || $0.isCanceled }
    }

    public var body: some View {
        VStack(spacing: 0) {
            topHeaderBar

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 18) {
                    downloadsDirectoryBanner

                    if filteredItems.isEmpty {
                        emptyDownloadsCard
                    } else {
                        VStack(spacing: 12) {
                            ForEach(filteredItems) { item in
                                DownloadItemCard(
                                    item: item,
                                    theme: theme,
                                    language: localization.currentLanguage,
                                    onCancel: { onCancelDownload(item.id) },
                                    onRevealInFinder: { onRevealInFinder(item.fullPath) },
                                    onOpenFile: { onOpenFile(item.fullPath) }
                                )
                            }
                        }
                    }
                }
                .frame(maxWidth: 780, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 28)
                .padding(.top, 24)
                .padding(.bottom, 36)
            }
            .background(theme.canvasBackground)
        }
        .background(theme.headerBackground)
        .prismDynamicTypography(typographyScale)
        .frame(minWidth: 560, minHeight: 360)
    }

    private var topHeaderBar: some View {
        HStack(spacing: 16) {
            HStack(spacing: 10) {
                InternalPageBrandBadge(symbol: "arrow.down.circle", theme: theme)
                Text(localization.t("downloads.title"))
                    .font(typographyScale.font(size: 19, weight: .bold))
                    .foregroundStyle(theme.primaryText)
                    .lineLimit(1)
            }

            InternalPageSearchField(
                placeholder: localization.t("downloads.search_placeholder"),
                text: $searchQuery,
                isFocused: $isSearchFocused,
                theme: theme
            )
            .frame(maxWidth: 420)

            Spacer(minLength: 8)

            InternalNalaOutlineButton(
                title: localization.t("downloads.clear_completed"),
                isDisabled: !hasCompletedOrCanceledItems,
                theme: theme,
                action: onClearCompleted
            )
        }
        .padding(.horizontal, 24)
        .frame(height: 68)
        .background(theme.headerBackground)
    }

    private var downloadsDirectoryBanner: some View {
        InternalNalaCard(theme: theme) {
            HStack(spacing: 12) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(theme.accentPeriwinkle)

                VStack(alignment: .leading, spacing: 2) {
                    Text(localization.t("downloads.location"))
                        .font(typographyScale.font(size: 12, weight: .semibold))
                        .foregroundStyle(theme.secondaryText)
                    Text(downloadsDirectoryPath)
                        .font(.system(size: typographyScale.scaled(13), design: .monospaced))
                        .foregroundStyle(theme.primaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                InternalNalaOutlineButton(
                    title: localization.t("downloads.change_location"),
                    theme: theme,
                    action: onOpenDownloadSettings
                )
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 13)
        }
    }

    private var emptyDownloadsCard: some View {
        InternalNalaCard(theme: theme) {
            VStack(spacing: 12) {
                Image(systemName: searchQuery.isEmpty ? "arrow.down.circle" : "magnifyingglass")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(theme.secondaryText)

                Text(searchQuery.isEmpty ? localization.t("downloads.empty") : localization.t("downloads.no_matches"))
                    .font(typographyScale.font(size: 14, weight: .medium))
                    .foregroundStyle(theme.primaryText)

                if !searchQuery.isEmpty {
                    InternalNalaOutlineButton(title: localization.t("history.clear_search"), theme: theme) {
                        searchQuery = ""
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 34)
            .padding(.horizontal, 24)
        }
    }
}

@MainActor
private struct DownloadItemCard: View {
    let item: DownloadDisplayItem
    let theme: InternalPageNalaTheme
    let language: PrismLanguage
    let onCancel: () -> Void
    let onRevealInFinder: () -> Void
    let onOpenFile: () -> Void

    private var fileSymbolName: String {
        let ext = (item.fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "dmg", "pkg", "zip", "tar", "gz", "xz":
            return "doc.zipper"
        case "pdf":
            return "doc.richtext"
        case "png", "jpg", "jpeg", "webp", "gif", "heic":
            return "photo"
        case "mp4", "mov", "mkv", "webm":
            return "film"
        case "mp3", "wav", "m4a", "flac":
            return "music.note"
        default:
            return "doc"
        }
    }

    private var progressFraction: Double {
        if item.totalBytes > 0 {
            return min(1.0, max(0.0, Double(item.receivedBytes) / Double(item.totalBytes)))
        }
        return Double(item.percentComplete) / 100.0
    }

    private var byteSummaryText: String {
        let received = InternalPageFormatters.byteCount.string(fromByteCount: item.receivedBytes)
        if item.totalBytes > 0 {
            let total = InternalPageFormatters.byteCount.string(fromByteCount: item.totalBytes)
            return "\(received) / \(total)"
        }
        return received
    }

    private var timeText: String {
        InternalPageFormatters.shortDateTime(for: item.startedAt, language: language)
    }

    @Environment(\.prismTypographyMetrics) private var typography

    var body: some View {
        InternalNalaCard(theme: theme) {
            HStack(alignment: .center, spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(theme.accentPeriwinkle.opacity(0.14))
                        .frame(width: 40, height: 40)

                    Image(systemName: fileSymbolName)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(item.isCanceled ? theme.secondaryText : theme.accentPeriwinkle)
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(item.fileName.isEmpty ? PrismL10n.t("downloads.untitled", language: language) : item.fileName)
                            .font(typography.font(size: 14, weight: .semibold))
                            .foregroundStyle(item.isCanceled ? theme.secondaryText : theme.primaryText)
                            .strikethrough(item.isCanceled, color: theme.secondaryText)
                            .lineLimit(1)

                        if item.isCanceled {
                            Text(PrismL10n.t("downloads.canceled", language: language))
                                .font(typography.font(size: 10.5, weight: .semibold))
                                .foregroundStyle(theme.destructiveTint)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(theme.destructiveTint.opacity(0.14))
                                .clipShape(Capsule())
                        }
                    }

                    Text(item.url)
                        .font(typography.font(size: 12))
                        .foregroundStyle(theme.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if item.isInProgress {
                        VStack(alignment: .leading, spacing: 5) {
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule()
                                        .fill(theme.progressTrack)
                                        .frame(height: 5)
                                    Capsule()
                                        .fill(theme.accentButtonPurple)
                                        .frame(width: max(8, geo.size.width * progressFraction), height: 5)
                                }
                            }
                            .frame(height: 5)

                            HStack(spacing: 8) {
                                Text("\(item.percentComplete)%")
                                    .font(typography.font(size: 11.5, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(theme.accentPeriwinkle)
                                Text(byteSummaryText)
                                    .font(typography.font(size: 11.5).monospacedDigit())
                                    .foregroundStyle(theme.secondaryText)
                            }
                        }
                        .padding(.top, 2)
                    } else {
                        HStack(spacing: 8) {
                            Text(item.isComplete ? byteSummaryText : PrismL10n.t("downloads.incomplete", language: language))
                                .font(typography.font(size: 11.5).monospacedDigit())
                                .foregroundStyle(theme.secondaryText)
                            Text("•")
                                .font(typography.font(size: 11))
                                .foregroundStyle(theme.secondaryText.opacity(0.6))
                            Text(timeText)
                                .font(typography.font(size: 11.5).monospacedDigit())
                                .foregroundStyle(theme.secondaryText)
                        }
                    }
                }

                Spacer(minLength: 10)

                if item.isInProgress {
                    InternalNalaOutlineButton(
                        title: PrismL10n.t("downloads.cancel", language: language),
                        tint: theme.destructiveTint,
                        theme: theme,
                        action: onCancel
                    )
                } else if item.isComplete {
                    HStack(spacing: 8) {
                        InternalNalaOutlineButton(
                            title: PrismL10n.t("downloads.show_in_finder", language: language),
                            isDisabled: item.fullPath.isEmpty,
                            theme: theme,
                            action: onRevealInFinder
                        )
                        InternalNalaPrimaryButton(
                            title: PrismL10n.t("downloads.open_file", language: language),
                            isDisabled: item.fullPath.isEmpty,
                            theme: theme,
                            action: onOpenFile
                        )
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 15)
        }
    }
}

// MARK: - Shared Brave Nala Internal Page Subviews

private struct InternalPageBrandBadge: View {
    let symbol: String
    let theme: InternalPageNalaTheme

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.accentPeriwinkle.opacity(0.18))
                .frame(width: 30, height: 30)
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.accentPeriwinkle)
        }
    }
}

/// Shared `@MainActor` observable favicon loader backed by `FaviconCache.shared`.
/// Keeps `NSImage` strictly on `@MainActor` (zero Swift 6 `Sendable` crossings) and
/// guards against stale async completions when list rows recycle.
@MainActor
final class SiteFaviconBox: ObservableObject {
    @Published private(set) var image: NSImage?
    private var currentURL: String = ""

    func load(pageURL: String) {
        guard currentURL != pageURL else { return }
        currentURL = pageURL
        image = nil

        guard let candidates = Self.candidateURLs(forPageURL: pageURL) else {
            return
        }
        if let cached = FaviconCache.shared.cachedImage(for: candidates.primary)
            ?? FaviconCache.shared.cachedImage(for: candidates.fallback)
        {
            image = cached
            return
        }

        let fallbackURL = candidates.fallback
        FaviconCache.shared.loadImage(for: candidates.primary) { [weak self] primary in
            guard let self, self.currentURL == pageURL else { return }
            if let primary {
                self.image = primary
                return
            }
            FaviconCache.shared.loadImage(for: fallbackURL) { [weak self] fallback in
                guard let self, self.currentURL == pageURL else { return }
                if let fallback {
                    self.image = fallback
                }
            }
        }
    }

    private static func candidateURLs(forPageURL urlString: String) -> (primary: String, fallback: String)? {
        guard let parsed = URL(string: urlString),
              let scheme = parsed.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = parsed.host,
              !host.isEmpty
        else {
            return nil
        }
        let primary = "\(scheme)://\(host)/favicon.ico"
        let encodedHost = host.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? host
        let fallback = "https://www.google.com/s2/favicons?domain=\(encodedHost)&sz=32"
        return (primary, fallback)
    }
}

@MainActor
private struct SiteFaviconBadge: View {
    let url: String
    let title: String
    let theme: InternalPageNalaTheme

    @StateObject private var favicon = SiteFaviconBox()

    private var initial: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.first.map { String($0).uppercased() } ?? "P"
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(theme.accentPeriwinkle.opacity(0.16))
                .frame(width: 28, height: 28)

            if let resolvedImage = favicon.image {
                Image(nsImage: resolvedImage)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 16, height: 16)
                    .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
            } else {
                Text(initial)
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(theme.accentPeriwinkle)
            }
        }
        .onAppear {
            favicon.load(pageURL: url)
        }
        .onChange(of: url) { _, newURL in
            favicon.load(pageURL: newURL)
        }
    }
}

private struct InternalPageSearchField: View {
    let placeholder: String
    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding
    let theme: InternalPageNalaTheme
    @Environment(\.prismTypographyMetrics) private var typography

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(theme.secondaryText)

            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(typography.font(size: 13.5))
                .foregroundStyle(theme.primaryText)
                .focused(isFocused)

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13.5))
                        .foregroundStyle(theme.secondaryText)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 13)
        .frame(height: max(38, typography.scaled(38)))
        .background(theme.searchFieldBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(
                    isFocused.wrappedValue ? theme.accentPeriwinkle.opacity(0.75) : theme.searchFieldBorder,
                    lineWidth: isFocused.wrappedValue ? 1.5 : 1
                )
        )
    }
}

private struct InternalNalaCard<Content: View>: View {
    let theme: InternalPageNalaTheme
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(theme.cardBorder, lineWidth: 1)
            )
    }
}

private struct InternalNalaDivider: View {
    let theme: InternalPageNalaTheme

    var body: some View {
        Rectangle()
            .fill(theme.rowDivider)
            .frame(height: 1)
    }
}

private struct InternalNalaOutlineButton: View {
    let title: String
    var tint: Color? = nil
    var isDisabled: Bool = false
    let theme: InternalPageNalaTheme
    let action: () -> Void

    @Environment(\.prismTypographyMetrics) private var typography
    @State private var isHovered = false

    var body: some View {
        let strokeColor = tint?.opacity(0.55) ?? theme.outlineButtonBorder
        let labelColor = tint ?? theme.primaryText

        Button(action: action) {
            Text(title)
                .font(typography.font(size: 12.5, weight: .medium))
                .foregroundStyle(labelColor)
                .lineLimit(1)
                .padding(.horizontal, 14)
                .frame(minHeight: max(32, typography.scaled(32)))
                .background(
                    Capsule()
                        .fill(isHovered ? theme.hoverFill : Color.clear)
                )
                .overlay(
                    Capsule()
                        .stroke(strokeColor, lineWidth: 1)
                )
                .opacity(isDisabled ? 0.45 : 1.0)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

private struct InternalNalaPrimaryButton: View {
    let title: String
    var isDisabled: Bool = false
    let theme: InternalPageNalaTheme
    let action: () -> Void

    @Environment(\.prismTypographyMetrics) private var typography

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(typography.font(size: 12.5, weight: .semibold))
                .foregroundStyle(Color.white)
                .lineLimit(1)
                .padding(.horizontal, 15)
                .frame(minHeight: max(32, typography.scaled(32)))
                .background(Capsule().fill(theme.accentButtonPurple))
                .opacity(isDisabled ? 0.45 : 1.0)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
    }
}

@MainActor
private enum InternalPageFormatters {
    private static var dateFormatters: [PrismLanguage: DateFormatter] = [:]

    static func shortDateTime(for date: Date, language: PrismLanguage) -> String {
        if let cached = dateFormatters[language] {
            return cached.string(from: date)
        }
        let formatter = DateFormatter()
        formatter.locale = language.locale
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        dateFormatters[language] = formatter
        return formatter.string(from: date)
    }

    static let byteCount: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()
}

private extension Color {
    init(nalaHex hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}
