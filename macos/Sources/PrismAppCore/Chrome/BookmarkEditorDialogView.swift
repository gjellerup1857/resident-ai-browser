import AppKit
import Combine
import SwiftUI

// ============================================================================
// Project Prism for macOS — Native Brave-Style Bookmark Editor Modal Dialog
// ============================================================================
// 1:1 native SwiftUI + borderless child AppKit `NSPanel` modal card centered
// over a translucent backdrop covering the owning browser window:
// - Dark mode faithfully mirrors Brave's signature palette (#1E1D25 card,
//   #17161E input/tree surface, #8C8CF8 2pt focus ring, #4A4684 full-bleed
//   folder highlight, #C5C4FF pill Save button with #1B1933 text).
// - Light mode adapts natively (#FFFFFF card, #F8F9FB surface, #5E60E6 accents).
// - All inputs use `NativeIMETextField` with full Taiwan Bopomofo / CJK IME
//   composition protection (`hasMarkedText()`) and live CEF focus handoff.

// MARK: - Dialog Modes & Results

/// Supported editing operations for the native Bookmark Editor modal dialog.
public enum BookmarkEditorMode: Sendable, Equatable {
    case editBookmark(ImportedBookmark)
    case addBookmark(initialFolderPath: [String], initialURL: String = "https://")
    case addFolder(initialParentPath: [String])
    case renameFolder(BookmarkBarFolder)

    public var isBookmarkMode: Bool {
        switch self {
        case .editBookmark, .addBookmark:
            return true
        case .addFolder, .renameFolder:
            return false
        }
    }

    public var showsFolderTree: Bool {
        switch self {
        case .editBookmark, .addBookmark, .addFolder:
            return true
        case .renameFolder:
            return false
        }
    }

    public var showsNewFolderButton: Bool {
        showsFolderTree
    }
}

/// Confirmed mutation emitted when the user submits the Bookmark Editor modal.
public enum BookmarkEditorResult: Sendable, Equatable {
    case editBookmark(original: ImportedBookmark, newTitle: String, newURL: String, newFolderPath: [String])
    case addBookmark(title: String, url: String, folderPath: [String])
    case addFolder(name: String, parentPath: [String])
    case renameFolder(folder: BookmarkBarFolder, newName: String)
}

// MARK: - Interactive Bookmark Folder Tree Model (100% Aligned with `BookmarkHistoryStore`)

/// A single folder node in the Bookmark Editor's expandable folder tree.
public struct BookmarkEditorFolderNode: Identifiable, Equatable, Sendable {
    public let id: String
    public let displayName: String
    /// Real `folderPath` stored in `BookmarkHistoryStore` (100% interoperable with `BookmarkBarTreeBuilder`).
    public let path: [String]
    public var children: [BookmarkEditorFolderNode]

    public init(
        displayName: String,
        path: [String],
        children: [BookmarkEditorFolderNode] = []
    ) {
        self.id = Self.nodeID(for: path)
        self.displayName = displayName
        self.path = path
        self.children = children
    }

    public static func nodeID(for path: [String]) -> String {
        path.joined(separator: "\u{1F}")
    }
}

/// Flattened visible row produced from `[BookmarkEditorFolderNode]` and the current expanded set.
public struct BookmarkEditorFolderRow: Identifiable, Equatable, Sendable {
    public let node: BookmarkEditorFolderNode
    public let depth: Int
    public let hasChildren: Bool
    public let isExpanded: Bool

    public var id: String { node.id }

    public init(node: BookmarkEditorFolderNode, depth: Int, hasChildren: Bool, isExpanded: Bool) {
        self.node = node
        self.depth = depth
        self.hasChildren = hasChildren
        self.isExpanded = isExpanded
    }
}

/// Builds the canonical 3-root interactive folder tree (`書籤列`, `其他書籤`, `行動版書籤`)
/// from `BookmarkHistoryStore` bookmarks & custom folders while preserving exact display order.
public enum BookmarkEditorFolderTreeBuilder: Sendable {
    public static let defaultOtherBookmarksRootName = "其他書籤"
    public static let defaultMobileBookmarksRootName = "行動版書籤"

    private static let otherOnlyNames: Set<String> = [
        "other bookmarks",
        "other",
        "其他書籤",
        "其他书签",
    ]

    private static let mobileOnlyNames: Set<String> = [
        "mobile bookmarks",
        "synced bookmarks",
        "synced",
        "行動版書籤",
        "移动设备书签",
    ]

    public static func isOtherBookmarksOnlyRoot(_ name: String) -> Bool {
        otherOnlyNames.contains(name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    public static func isMobileBookmarksOnlyRoot(_ name: String) -> Bool {
        mobileOnlyNames.contains(name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// Reconstructs the 3 standard roots (`書籤列`, `其他書籤`, `行動版書籤`) with all nested
    /// folders discovered from `bookmarks`, `customFolders`, and an optional `ensuringPath`.
    public static func buildRoots(
        bookmarks: [ImportedBookmark],
        customFolders: [[String]],
        ensuringPath: [String]? = nil
    ) -> [BookmarkEditorFolderNode] {
        var allPaths: [[String]] = []
        allPaths.reserveCapacity(bookmarks.count + customFolders.count + 1)

        for bookmark in bookmarks {
            let cleaned = cleanPath(bookmark.folderPath)
            if !cleaned.isEmpty {
                allPaths.append(cleaned)
            }
        }
        for folder in customFolders {
            let cleaned = cleanPath(folder)
            if !cleaned.isEmpty {
                allPaths.append(cleaned)
            }
        }
        if let ensuringPath {
            let cleaned = cleanPath(ensuringPath)
            if !cleaned.isEmpty {
                allPaths.append(cleaned)
            }
        }

        // Preserve existing root segment names when present so moving bookmarks stays 100% consistent
        // with imported Brave / Chrome / Safari paths.
        let barRootName = allPaths.first(where: {
            if let first = $0.first { return BookmarkBarTreeBuilder.isBookmarksBarRoot(first) }
            return false
        })?.first ?? BookmarkBarTreeBuilder.defaultBookmarksBarRootName

        let otherRootName = allPaths.first(where: {
            if let first = $0.first { return isOtherBookmarksOnlyRoot(first) }
            return false
        })?.first ?? defaultOtherBookmarksRootName

        let mobileRootName = allPaths.first(where: {
            if let first = $0.first { return isMobileBookmarksOnlyRoot(first) }
            return false
        })?.first ?? defaultMobileBookmarksRootName

        var barChildren: [BookmarkEditorFolderNode] = []
        var otherChildren: [BookmarkEditorFolderNode] = []
        var mobileChildren: [BookmarkEditorFolderNode] = []

        for path in allPaths {
            guard let first = path.first else { continue }
            if BookmarkBarTreeBuilder.isBookmarksBarRoot(first) {
                let relative = Array(path.dropFirst())
                if !relative.isEmpty {
                    ensureSubpath(relative, basePath: [barRootName], into: &barChildren)
                }
            } else if isOtherBookmarksOnlyRoot(first) {
                let relative = Array(path.dropFirst())
                if !relative.isEmpty {
                    ensureSubpath(relative, basePath: [otherRootName], into: &otherChildren)
                }
            } else if isMobileBookmarksOnlyRoot(first) {
                let relative = Array(path.dropFirst())
                if !relative.isEmpty {
                    ensureSubpath(relative, basePath: [mobileRootName], into: &mobileChildren)
                }
            } else {
                // Custom top-level folder (e.g. Arc Spaces) lives directly under Bookmarks Bar while
                // keeping its real folderPath prefix intact.
                ensureSubpath(path, basePath: [], into: &barChildren)
            }
        }

        return [
            BookmarkEditorFolderNode(
                displayName: localizedRootTitle(.bookmarksBar),
                path: [barRootName],
                children: barChildren
            ),
            BookmarkEditorFolderNode(
                displayName: localizedRootTitle(.otherBookmarks),
                path: [otherRootName],
                children: otherChildren
            ),
            BookmarkEditorFolderNode(
                displayName: localizedRootTitle(.mobileBookmarks),
                path: [mobileRootName],
                children: mobileChildren
            ),
        ]
    }

    /// Resolves any raw `folderPath` into the matching canonical node path within `roots`.
    public static func resolveSelectionPath(
        for rawPath: [String],
        in roots: [BookmarkEditorFolderNode]
    ) -> [String] {
        let cleaned = cleanPath(rawPath)
        guard let barRoot = roots.first else {
            return cleaned.isEmpty ? [BookmarkBarTreeBuilder.defaultBookmarksBarRootName] : cleaned
        }
        guard let first = cleaned.first else {
            return barRoot.path
        }

        if let exact = findNode(withPath: cleaned, in: roots) {
            return exact.path
        }

        // Normalize root alias (e.g. "Bookmarks Bar" -> "書籤列") when matching.
        let tail = Array(cleaned.dropFirst())
        if BookmarkBarTreeBuilder.isBookmarksBarRoot(first), let rootName = barRoot.path.first {
            let normalized = [rootName] + tail
            if let match = findNode(withPath: normalized, in: roots) {
                return match.path
            }
            return barRoot.path
        }
        if isOtherBookmarksOnlyRoot(first), roots.indices.contains(1), let rootName = roots[1].path.first {
            let normalized = [rootName] + tail
            if let match = findNode(withPath: normalized, in: roots) {
                return match.path
            }
            return roots[1].path
        }
        if isMobileBookmarksOnlyRoot(first), roots.indices.contains(2), let rootName = roots[2].path.first {
            let normalized = [rootName] + tail
            if let match = findNode(withPath: normalized, in: roots) {
                return match.path
            }
            return roots[2].path
        }
        return barRoot.path
    }

    /// Returns the node IDs of all ancestors leading to `targetPath` so the selected node is visible.
    public static func ancestorNodeIDs(
        for targetPath: [String],
        in roots: [BookmarkEditorFolderNode]
    ) -> Set<String> {
        var result = Set<String>()
        func walk(_ node: BookmarkEditorFolderNode) -> Bool {
            if node.path == targetPath {
                return true
            }
            for child in node.children {
                if walk(child) {
                    result.insert(node.id)
                    return true
                }
            }
            return false
        }
        for root in roots {
            _ = walk(root)
        }
        return result
    }

    /// Flattens visible rows in pre-order traversal according to `expandedIDs`.
    public static func flattenedRows(
        from roots: [BookmarkEditorFolderNode],
        expandedIDs: Set<String>
    ) -> [BookmarkEditorFolderRow] {
        var rows: [BookmarkEditorFolderRow] = []
        func appendRows(_ nodes: [BookmarkEditorFolderNode], depth: Int) {
            for node in nodes {
                let hasChildren = !node.children.isEmpty
                let isExpanded = hasChildren && expandedIDs.contains(node.id)
                rows.append(
                    BookmarkEditorFolderRow(
                        node: node,
                        depth: depth,
                        hasChildren: hasChildren,
                        isExpanded: isExpanded
                    )
                )
                if isExpanded {
                    appendRows(node.children, depth: depth + 1)
                }
            }
        }
        appendRows(roots, depth: 0)
        return rows
    }

    private static func findNode(
        withPath targetPath: [String],
        in nodes: [BookmarkEditorFolderNode]
    ) -> BookmarkEditorFolderNode? {
        for node in nodes {
            if node.path == targetPath {
                return node
            }
            if let nested = findNode(withPath: targetPath, in: node.children) {
                return nested
            }
        }
        return nil
    }

    private static func ensureSubpath(
        _ segments: [String],
        basePath: [String],
        into nodes: inout [BookmarkEditorFolderNode]
    ) {
        guard let head = segments.first else { return }
        let tail = Array(segments.dropFirst())
        let fullPath = basePath + [head]

        if let existingIndex = nodes.firstIndex(where: { $0.displayName == head && $0.path == fullPath }) {
            ensureSubpath(tail, basePath: fullPath, into: &nodes[existingIndex].children)
        } else if let existingByName = nodes.firstIndex(where: { $0.displayName == head }) {
            ensureSubpath(tail, basePath: nodes[existingByName].path, into: &nodes[existingByName].children)
        } else {
            var newNode = BookmarkEditorFolderNode(displayName: head, path: fullPath, children: [])
            ensureSubpath(tail, basePath: fullPath, into: &newNode.children)
            nodes.append(newNode)
        }
    }

    private static func cleanPath(_ raw: [String]) -> [String] {
        raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private enum StandardRootKind {
        case bookmarksBar
        case otherBookmarks
        case mobileBookmarks
    }

    private static func localizedRootTitle(_ kind: StandardRootKind) -> String {
        switch PrismL10n.currentLanguage {
        case .zhHant:
            switch kind {
            case .bookmarksBar: return "書籤列"
            case .otherBookmarks: return "其他書籤"
            case .mobileBookmarks: return "行動版書籤"
            }
        case .zhHans:
            switch kind {
            case .bookmarksBar: return "书签栏"
            case .otherBookmarks: return "其他书签"
            case .mobileBookmarks: return "移动设备书签"
            }
        case .english:
            switch kind {
            case .bookmarksBar: return "Bookmarks Bar"
            case .otherBookmarks: return "Other Bookmarks"
            case .mobileBookmarks: return "Mobile Bookmarks"
            }
        case .japanese:
            switch kind {
            case .bookmarksBar: return "ブックマークバー"
            case .otherBookmarks: return "その他のブックマーク"
            case .mobileBookmarks: return "モバイルのブックマーク"
            }
        }
    }
}

// MARK: - Observable ViewModel (Unit-Testable State & Inline Folder Creation)

/// `@MainActor` state manager for the Bookmark Editor modal dialog.
@MainActor
public final class BookmarkEditorViewModel: ObservableObject {
    public let mode: BookmarkEditorMode

    @Published public var nameText: String
    @Published public var urlText: String
    @Published public var selectedFolderPath: [String]
    @Published public private(set) var roots: [BookmarkEditorFolderNode]
    @Published public var expandedNodeIDs: Set<String>
    @Published public private(set) var inlineNewFolderParentPath: [String]?
    @Published public var inlineNewFolderName: String = ""
    @Published public var validationError: String?
    @Published public var isNameFieldFocused: Bool = false
    @Published public var isURLFieldFocused: Bool = false

    private var bookmarksSnapshot: [ImportedBookmark]
    private var customFoldersSnapshot: [[String]]
    private var isCommittingInlineFolder: Bool = false

    public var onCreateInlineFolder: ((_ parentPath: [String], _ folderName: String) -> [String]?)?
    public var onConfirm: ((BookmarkEditorResult) -> Void)?
    public var onCancel: (() -> Void)?

    public var isEditingInlineNewFolder: Bool {
        inlineNewFolderParentPath != nil
    }

    /// Visible flattened folder rows according to the current expanded set.
    public var visibleFolderRows: [BookmarkEditorFolderRow] {
        BookmarkEditorFolderTreeBuilder.flattenedRows(from: roots, expandedIDs: expandedNodeIDs)
    }

    public init(
        mode: BookmarkEditorMode,
        bookmarks: [ImportedBookmark],
        customFolders: [[String]],
        onCreateInlineFolder: ((_ parentPath: [String], _ folderName: String) -> [String]?)? = nil,
        onConfirm: ((BookmarkEditorResult) -> Void)? = nil,
        onCancel: (() -> Void)? = nil
    ) {
        self.mode = mode
        self.bookmarksSnapshot = bookmarks
        self.customFoldersSnapshot = customFolders
        self.onCreateInlineFolder = onCreateInlineFolder
        self.onConfirm = onConfirm
        self.onCancel = onCancel

        let initialPath: [String]
        switch mode {
        case .editBookmark(let bookmark):
            self.nameText = bookmark.isIconOnly ? "" : bookmark.title
            self.urlText = bookmark.url
            initialPath = bookmark.folderPath
        case .addBookmark(let folderPath, let initialURL):
            self.nameText = ""
            self.urlText = initialURL
            initialPath = folderPath
        case .addFolder(let parentPath):
            self.nameText = Self.defaultNewFolderName()
            self.urlText = ""
            initialPath = parentPath
        case .renameFolder(let folder):
            self.nameText = folder.name
            self.urlText = ""
            initialPath = folder.path
        }

        let builtRoots = BookmarkEditorFolderTreeBuilder.buildRoots(
            bookmarks: bookmarks,
            customFolders: customFolders,
            ensuringPath: initialPath
        )
        let resolvedSelection = BookmarkEditorFolderTreeBuilder.resolveSelectionPath(
            for: initialPath,
            in: builtRoots
        )

        var initialExpanded = BookmarkEditorFolderTreeBuilder.ancestorNodeIDs(
            for: resolvedSelection,
            in: builtRoots
        )
        // Always expand `書籤列` by default so real bar folders (`平台`, `Work`, `軟體`, ...) are immediately browsable.
        if let barRoot = builtRoots.first {
            initialExpanded.insert(barRoot.id)
        }

        self.roots = builtRoots
        self.selectedFolderPath = resolvedSelection
        self.expandedNodeIDs = initialExpanded
    }

    public func toggleExpand(nodeID: String) {
        if expandedNodeIDs.contains(nodeID) {
            expandedNodeIDs.remove(nodeID)
        } else {
            expandedNodeIDs.insert(nodeID)
        }
    }

    public func selectFolder(path: [String]) {
        if isEditingInlineNewFolder {
            _ = commitInlineNewFolder()
        }
        selectedFolderPath = path
        validationError = nil
    }

    /// Starts inline creation of a new subfolder directly beneath the currently selected folder.
    public func beginInlineNewFolder() {
        guard mode.showsNewFolderButton else { return }
        if isEditingInlineNewFolder {
            _ = commitInlineNewFolder()
        }
        validationError = nil
        let parentPath = selectedFolderPath.isEmpty
            ? (roots.first?.path ?? [BookmarkBarTreeBuilder.defaultBookmarksBarRootName])
            : selectedFolderPath
        let parentID = BookmarkEditorFolderNode.nodeID(for: parentPath)
        expandedNodeIDs.insert(parentID)
        inlineNewFolderName = Self.defaultNewFolderName()
        inlineNewFolderParentPath = parentPath
    }

    /// Persists the inline new folder into `BookmarkHistoryStore` (via `onCreateInlineFolder`),
    /// rebuilds the tree, expands its parent, and selects the newly created folder.
    @discardableResult
    public func commitInlineNewFolder() -> [String]? {
        guard !isCommittingInlineFolder, let parentPath = inlineNewFolderParentPath else {
            return nil
        }
        isCommittingInlineFolder = true
        defer { isCommittingInlineFolder = false }

        NativeIMETextField.commitActiveIMEComposition()
        let cleanedName = inlineNewFolderName
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        inlineNewFolderParentPath = nil
        inlineNewFolderName = ""

        guard !cleanedName.isEmpty else {
            return nil
        }

        let createdPath: [String]
        if let handler = onCreateInlineFolder {
            guard let persisted = handler(parentPath, cleanedName) else {
                return nil
            }
            createdPath = persisted
        } else {
            createdPath = parentPath + [cleanedName]
        }

        if !customFoldersSnapshot.contains(createdPath) {
            customFoldersSnapshot.append(createdPath)
        }
        roots = BookmarkEditorFolderTreeBuilder.buildRoots(
            bookmarks: bookmarksSnapshot,
            customFolders: customFoldersSnapshot,
            ensuringPath: createdPath
        )
        let resolved = BookmarkEditorFolderTreeBuilder.resolveSelectionPath(
            for: createdPath,
            in: roots
        )
        selectedFolderPath = resolved
        expandedNodeIDs.formUnion(
            BookmarkEditorFolderTreeBuilder.ancestorNodeIDs(for: resolved, in: roots)
        )
        expandedNodeIDs.insert(BookmarkEditorFolderNode.nodeID(for: parentPath))
        return resolved
    }

    /// Cancels inline subfolder creation without dismissing the modal dialog.
    public func cancelInlineNewFolder() {
        inlineNewFolderParentPath = nil
        inlineNewFolderName = ""
    }

    /// Commits any active IME composition, validates all fields, and emits `BookmarkEditorResult`.
    @discardableResult
    public func submit() -> Bool {
        NativeIMETextField.commitActiveIMEComposition()
        if isEditingInlineNewFolder {
            _ = commitInlineNewFolder()
        }
        validationError = nil

        switch mode {
        case .editBookmark(let original):
            guard let safeURL = BookmarksBarView.normalizeBookmarkInputURL(urlText) else {
                validationError = Self.localizedText(.invalidURLError)
                return false
            }
            let targetPath = selectedFolderPath.isEmpty
                ? (roots.first?.path ?? [BookmarkBarTreeBuilder.defaultBookmarksBarRootName])
                : selectedFolderPath
            onConfirm?(
                .editBookmark(
                    original: original,
                    newTitle: nameText,
                    newURL: safeURL,
                    newFolderPath: targetPath
                )
            )
            return true

        case .addBookmark:
            guard let safeURL = BookmarksBarView.normalizeBookmarkInputURL(urlText) else {
                validationError = Self.localizedText(.invalidURLError)
                return false
            }
            let targetPath = selectedFolderPath.isEmpty
                ? (roots.first?.path ?? [BookmarkBarTreeBuilder.defaultBookmarksBarRootName])
                : selectedFolderPath
            onConfirm?(
                .addBookmark(
                    title: nameText,
                    url: safeURL,
                    folderPath: targetPath
                )
            )
            return true

        case .addFolder:
            let cleanedName = nameText
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanedName.isEmpty else {
                validationError = Self.localizedText(.emptyFolderNameError)
                return false
            }
            let parentPath = selectedFolderPath.isEmpty
                ? (roots.first?.path ?? [BookmarkBarTreeBuilder.defaultBookmarksBarRootName])
                : selectedFolderPath
            onConfirm?(.addFolder(name: cleanedName, parentPath: parentPath))
            return true

        case .renameFolder(let folder):
            let cleanedName = nameText
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanedName.isEmpty else {
                validationError = Self.localizedText(.emptyFolderNameError)
                return false
            }
            onConfirm?(.renameFolder(folder: folder, newName: cleanedName))
            return true
        }
    }

    public func cancel() {
        cancelInlineNewFolder()
        onCancel?()
    }

    // MARK: - Localized Copy Helpers

    enum CopyKey {
        case titleEditBookmark
        case titleAddBookmark
        case titleAddFolder
        case titleRenameFolder
        case fieldName
        case fieldURL
        case namePlaceholderIconOnly
        case folderNamePlaceholder
        case urlPlaceholder
        case newFolderButton
        case cancelButton
        case saveButton
        case invalidURLError
        case emptyFolderNameError
    }

    var dialogTitle: String {
        switch mode {
        case .editBookmark: return Self.localizedText(.titleEditBookmark)
        case .addBookmark: return Self.localizedText(.titleAddBookmark)
        case .addFolder: return Self.localizedText(.titleAddFolder)
        case .renameFolder: return Self.localizedText(.titleRenameFolder)
        }
    }

    static func defaultNewFolderName() -> String {
        switch PrismL10n.currentLanguage {
        case .zhHant: return "新資料夾"
        case .zhHans: return "新建文件夹"
        case .english: return "New Folder"
        case .japanese: return "新しいフォルダ"
        }
    }

    static func localizedText(_ key: CopyKey) -> String {
        switch PrismL10n.currentLanguage {
        case .zhHant:
            switch key {
            case .titleEditBookmark: return "編輯書籤"
            case .titleAddBookmark: return "新增書籤"
            case .titleAddFolder: return "新增資料夾"
            case .titleRenameFolder: return "重新命名資料夾"
            case .fieldName: return "名稱"
            case .fieldURL: return "網址"
            case .namePlaceholderIconOnly: return "留空以僅顯示網站圖示"
            case .folderNamePlaceholder: return "輸入資料夾名稱"
            case .urlPlaceholder: return "https://example.com"
            case .newFolderButton: return "新資料夾"
            case .cancelButton: return "取消"
            case .saveButton: return "儲存"
            case .invalidURLError: return "請輸入有效的 http:// 或 https:// 網址。"
            case .emptyFolderNameError: return "請輸入資料夾名稱。"
            }
        case .zhHans:
            switch key {
            case .titleEditBookmark: return "编辑书签"
            case .titleAddBookmark: return "添加书签"
            case .titleAddFolder: return "添加文件夹"
            case .titleRenameFolder: return "重命名文件夹"
            case .fieldName: return "名称"
            case .fieldURL: return "网址"
            case .namePlaceholderIconOnly: return "留空以仅显示网站图标"
            case .folderNamePlaceholder: return "输入文件夹名称"
            case .urlPlaceholder: return "https://example.com"
            case .newFolderButton: return "新建文件夹"
            case .cancelButton: return "取消"
            case .saveButton: return "保存"
            case .invalidURLError: return "请输入有效的 http:// 或 https:// 网址。"
            case .emptyFolderNameError: return "请输入文件夹名称。"
            }
        case .english:
            switch key {
            case .titleEditBookmark: return "Edit bookmark"
            case .titleAddBookmark: return "Add bookmark"
            case .titleAddFolder: return "Add folder"
            case .titleRenameFolder: return "Rename folder"
            case .fieldName: return "Name"
            case .fieldURL: return "URL"
            case .namePlaceholderIconOnly: return "Leave blank for icon only"
            case .folderNamePlaceholder: return "Folder name"
            case .urlPlaceholder: return "https://example.com"
            case .newFolderButton: return "New folder"
            case .cancelButton: return "Cancel"
            case .saveButton: return "Save"
            case .invalidURLError: return "Enter a valid http:// or https:// URL."
            case .emptyFolderNameError: return "Folder name cannot be empty."
            }
        case .japanese:
            switch key {
            case .titleEditBookmark: return "ブックマークを編集"
            case .titleAddBookmark: return "ブックマークを追加"
            case .titleAddFolder: return "フォルダを追加"
            case .titleRenameFolder: return "フォルダ名を変更"
            case .fieldName: return "名前"
            case .fieldURL: return "URL"
            case .namePlaceholderIconOnly: return "空欄でアイコンのみ表示"
            case .folderNamePlaceholder: return "フォルダ名を入力"
            case .urlPlaceholder: return "https://example.com"
            case .newFolderButton: return "新しいフォルダ"
            case .cancelButton: return "キャンセル"
            case .saveButton: return "保存"
            case .invalidURLError: return "有効な http:// または https:// URL を入力してください。"
            case .emptyFolderNameError: return "フォルダ名を入力してください。"
            }
        }
    }
}

// MARK: - Native Centered Backdrop Child NSPanel & RAII Monitor Box

/// Pure native borderless AppKit `NSPanel` covering the owning browser window with a translucent
/// backdrop while centering the Brave-style Bookmark Editor card and accepting CJK IME key focus.
@MainActor
public final class BookmarkEditorBackdropPanel: NSPanel {
    public init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        animationBehavior = .none
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }
}

private final class BookmarkEditorUnconstrainedHostingView<Content: View>: NSHostingView<Content> {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }
}

private final class BookmarkEditorMonitorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var eventMonitors: [Any] = []
    private var notificationTokens: [NSObjectProtocol] = []
    private let notificationCenter: NotificationCenter

    init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
    }

    func addEventMonitor(_ monitor: Any?) {
        guard let monitor else { return }
        lock.lock()
        eventMonitors.append(monitor)
        lock.unlock()
    }

    func addNotificationToken(_ token: NSObjectProtocol) {
        lock.lock()
        notificationTokens.append(token)
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        let monitors = eventMonitors
        let tokens = notificationTokens
        eventMonitors.removeAll()
        notificationTokens.removeAll()
        lock.unlock()

        for monitor in monitors {
            NSEvent.removeMonitor(monitor)
        }
        for token in tokens {
            notificationCenter.removeObserver(token)
        }
    }

    deinit {
        removeAll()
    }
}

// MARK: - Modal Controller

/// Manages the centered translucent backdrop child `NSPanel` for editing/adding bookmarks & folders,
/// releasing Live CEF focus on open, tracking parent window resize/move/close, and guarding IME `Esc`.
@MainActor
public final class BookmarkEditorModalController: NSObject, ObservableObject {
    public static let standardCardSize = NSSize(width: 520, height: 520)
    public static let addFolderCardSize = NSSize(width: 520, height: 468)
    public static let renameFolderCardSize = NSSize(width: 440, height: 190)

    @Published public private(set) var isShown: Bool = false

    public private(set) var panel: BookmarkEditorBackdropPanel?
    public private(set) var activeViewModel: BookmarkEditorViewModel?
    public private(set) var currentOverlayFrame: NSRect?
    public private(set) var currentCardSize: NSSize = BookmarkEditorModalController.standardCardSize

    public var onDidClose: (@MainActor () -> Void)?

    public let notificationCenter: NotificationCenter
    private weak var parentWindow: NSWindow?
    private let monitorBox: BookmarkEditorMonitorBox

    public init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
        // Window lifecycle notifications (`didResize`/`didMove`/`willClose`) are always delivered on `.default`.
        self.monitorBox = BookmarkEditorMonitorBox(notificationCenter: .default)
        super.init()
    }

    /// Returns the fixed card dimensions matching Brave's layout for each editor mode.
    public static func preferredCardSize(for mode: BookmarkEditorMode) -> NSSize {
        switch mode {
        case .editBookmark, .addBookmark:
            return standardCardSize
        case .addFolder:
            return addFolderCardSize
        case .renameFolder:
            return renameFolderCardSize
        }
    }

    /// Computes the overlay panel frame covering `windowFrameInScreen` cleanly (expanding gently
    /// around the window center only if the host window is narrower/shorter than the modal card).
    public static func computeOverlayFrame(
        windowFrameInScreen: NSRect,
        cardSize: NSSize
    ) -> NSRect {
        let minWidth = cardSize.width + 32
        let minHeight = cardSize.height + 32
        let width = max(windowFrameInScreen.width, minWidth)
        let height = max(windowFrameInScreen.height, minHeight)
        let originX = windowFrameInScreen.midX - width / 2.0
        let originY = windowFrameInScreen.midY - height / 2.0
        return NSRect(x: floor(originX), y: floor(originY), width: floor(width), height: floor(height))
    }

    /// Computes the exact centered card frame inside an overlay of `overlaySize`.
    public static func computeCenteredCardFrame(
        overlaySize: NSSize,
        cardSize: NSSize
    ) -> NSRect {
        let x = floor((overlaySize.width - cardSize.width) / 2.0)
        let y = floor((overlaySize.height - cardSize.height) / 2.0)
        return NSRect(x: x, y: y, width: cardSize.width, height: cardSize.height)
    }

    /// Presents the Brave-style Bookmark Editor modal centered over `parentWindow`.
    public func present(
        in parentWindow: NSWindow,
        mode: BookmarkEditorMode,
        bookmarks: [ImportedBookmark],
        customFolders: [[String]],
        onCreateInlineFolder: ((_ parentPath: [String], _ folderName: String) -> [String]?)? = nil,
        onConfirm: @escaping (BookmarkEditorResult) -> Void
    ) {
        if isShown {
            close()
        }

        self.parentWindow = parentWindow
        let cardSize = Self.preferredCardSize(for: mode)
        self.currentCardSize = cardSize

        // Release Live CEF focus cleanly before handing TSM / Taiwan Bopomofo IME to the modal card.
        parentWindow.makeFirstResponder(nil)
        notificationCenter.post(
            name: .prismPopoverWillPresentTextInput,
            object: parentWindow
        )

        let viewModel = BookmarkEditorViewModel(
            mode: mode,
            bookmarks: bookmarks,
            customFolders: customFolders,
            onCreateInlineFolder: onCreateInlineFolder,
            onConfirm: { [weak self] result in
                onConfirm(result)
                self?.close()
            },
            onCancel: { [weak self] in
                self?.close()
            }
        )
        self.activeViewModel = viewModel

        let overlayFrame = Self.computeOverlayFrame(
            windowFrameInScreen: parentWindow.frame,
            cardSize: cardSize
        )
        let createdPanel = BookmarkEditorBackdropPanel(contentRect: overlayFrame)
        createdPanel.appearance = parentWindow.effectiveAppearance

        let rootView = BookmarkEditorDialogOverlayView(
            viewModel: viewModel,
            cardSize: cardSize
        )
        let hostingView = BookmarkEditorUnconstrainedHostingView(rootView: rootView)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.layer?.cornerRadius = 10
        hostingView.layer?.masksToBounds = true
        hostingView.frame = NSRect(origin: .zero, size: overlayFrame.size)
        hostingView.autoresizingMask = [.width, .height]
        if #available(macOS 13.0, *) {
            hostingView.sizingOptions = []
        }
        hostingView.setContentHuggingPriority(.init(1), for: .horizontal)
        hostingView.setContentHuggingPriority(.init(1), for: .vertical)
        hostingView.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        hostingView.setContentCompressionResistancePriority(.init(1), for: .vertical)
        createdPanel.contentView = hostingView

        parentWindow.addChildWindow(createdPanel, ordered: .above)
        createdPanel.setFrame(overlayFrame, display: true)
        createdPanel.alphaValue = 1.0
        createdPanel.makeKeyAndOrderFront(nil)

        self.panel = createdPanel
        self.currentOverlayFrame = overlayFrame
        self.isShown = true

        installMonitors(for: createdPanel, parentWindow: parentWindow)

        // Auto-select existing name text once the auto-focused `NativeIMETextField` attaches its Field Editor,
        // strictly skipping when CJK/Bopomofo marked text is already active.
        let shouldAutoSelect = !viewModel.nameText.isEmpty
        if shouldAutoSelect {
            Task { @MainActor [weak createdPanel] in
                try? await Task.sleep(for: .milliseconds(40))
                guard let createdPanel, createdPanel.isVisible,
                      let editor = createdPanel.firstResponder as? NSTextView,
                      !editor.hasMarkedText()
                else {
                    return
                }
                let fullLength = (editor.string as NSString).length
                if fullLength > 0 {
                    editor.setSelectedRange(NSRange(location: 0, length: fullLength))
                }
            }
        }
    }

    /// Re-centers the modal backdrop panel when the parent window moves or resizes.
    public func repositionIfShown() {
        guard isShown, let panel, let parentWindow else { return }
        panel.appearance = parentWindow.effectiveAppearance
        let updated = Self.computeOverlayFrame(
            windowFrameInScreen: parentWindow.frame,
            cardSize: currentCardSize
        )
        currentOverlayFrame = updated
        panel.setFrame(updated, display: true)
    }

    /// Closes the modal dialog cleanly, releasing child-window linkage, monitors, and focus notifications.
    public func close() {
        monitorBox.removeAll()
        // CRITICAL (CR-BMUI-1): Discard any uncommitted inline "New Folder" draft BEFORE tearing down
        // the panel/contentView so `NSTextField.controlTextDidEndEditing` -> `onFocusChanged(false)`
        // can never accidentally persist an unconfirmed folder on Cancel, backdrop click, or window close.
        activeViewModel?.cancelInlineNewFolder()

        let closingParent = parentWindow
        let wasShown = isShown

        if let panel {
            closingParent?.removeChildWindow(panel)
            panel.orderOut(nil)
            panel.contentView = nil
        }

        self.panel = nil
        self.activeViewModel = nil
        self.currentOverlayFrame = nil
        self.parentWindow = nil
        self.isShown = false

        if wasShown {
            notificationCenter.post(
                name: .prismPopoverDidCloseTextInput,
                object: closingParent
            )
            onDidClose?()
        }
    }

    /// Testable Esc key handler:
    /// 1. Never intercepts Esc while a Taiwan Bopomofo / CJK IME `NSTextView` has active `hasMarkedText()`.
    /// 2. Cancels inline "New Folder" editing first if active.
    /// 3. Otherwise dismisses the modal dialog.
    @discardableResult
    public func handleEscapeKeyEvent() -> Bool {
        guard isShown, let panel else { return false }
        if let editor = panel.firstResponder as? NSTextView, editor.hasMarkedText() {
            return false
        }
        if let vm = activeViewModel, vm.isEditingInlineNewFolder {
            vm.cancelInlineNewFolder()
            return true
        }
        close()
        return true
    }

    private func installMonitors(
        for panel: BookmarkEditorBackdropPanel,
        parentWindow: NSWindow
    ) {
        monitorBox.removeAll()

        let localEsc = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, Thread.isMainThread else { return event }
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return false }
                return self.handleEscapeKeyEvent()
            }
            return consumed ? nil : event
        }
        monitorBox.addEventMonitor(localEsc)

        let center = NotificationCenter.default
        let resizeToken = center.addObserver(
            forName: NSWindow.didResizeNotification,
            object: parentWindow,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.repositionIfShown()
            }
        }
        monitorBox.addNotificationToken(resizeToken)

        let moveToken = center.addObserver(
            forName: NSWindow.didMoveNotification,
            object: parentWindow,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.repositionIfShown()
            }
        }
        monitorBox.addNotificationToken(moveToken)

        let closeToken = center.addObserver(
            forName: NSWindow.willCloseNotification,
            object: parentWindow,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.close()
            }
        }
        monitorBox.addNotificationToken(closeToken)
    }
}

// MARK: - 1:1 Brave Palette & SwiftUI Modal View

private struct BookmarkEditorPalette {
    let colorScheme: ColorScheme

    var isDark: Bool { colorScheme == .dark }

    var backdropScrim: Color {
        Color.black.opacity(isDark ? 0.45 : 0.34)
    }

    var cardBackground: Color {
        isDark ? Color(bmHex: 0x1E1D25) : Color(bmHex: 0xFFFFFF)
    }

    var cardBorder: Color {
        isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.10)
    }

    var surfaceBackground: Color {
        isDark ? Color(bmHex: 0x17161E) : Color(bmHex: 0xF8F9FB)
    }

    var fieldBorder: Color {
        isDark ? Color.white.opacity(0.24) : Color.black.opacity(0.16)
    }

    var fieldFocusRing: Color {
        Color(bmHex: 0x8C8CF8)
    }

    var treeBorder: Color {
        isDark ? Color.white.opacity(0.22) : Color.black.opacity(0.14)
    }

    var selectedRowBackground: Color {
        isDark ? Color(bmHex: 0x4A4684) : Color(bmHex: 0x5E60E6)
    }

    var hoveredRowBackground: Color {
        isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.04)
    }

    var primaryText: Color {
        isDark ? Color.white.opacity(0.95) : Color(bmHex: 0x1B1D24)
    }

    var labelText: Color {
        isDark ? Color.white.opacity(0.84) : Color(bmHex: 0x3D4150)
    }

    var secondaryIcon: Color {
        isDark ? Color.white.opacity(0.76) : Color(bmHex: 0x525768)
    }

    var outlinePillBorder: Color {
        isDark ? Color.white.opacity(0.26) : Color.black.opacity(0.18)
    }

    var outlinePillText: Color {
        isDark ? Color(bmHex: 0xE8E8F4) : Color(bmHex: 0x1B1D24)
    }

    var outlinePillHoverFill: Color {
        isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.045)
    }

    var saveButtonFill: Color {
        isDark ? Color(bmHex: 0xC5C4FF) : Color(bmHex: 0x5E60E6)
    }

    var saveButtonText: Color {
        isDark ? Color(bmHex: 0x1B1933) : Color.white
    }

    var errorAccent: Color {
        isDark ? Color(bmHex: 0xFF7B7B) : Color(bmHex: 0xC62828)
    }
}

@MainActor
private struct BookmarkEditorDialogOverlayView: View {
    @ObservedObject var viewModel: BookmarkEditorViewModel
    let cardSize: NSSize

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredRowID: String?
    @State private var hoveredButtonID: String?

    private var palette: BookmarkEditorPalette {
        BookmarkEditorPalette(colorScheme: colorScheme)
    }

    var body: some View {
        ZStack {
            // Translucent backdrop covering the owning browser window; clicking outside closes modal.
            palette.backdropScrim
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    viewModel.cancel()
                }

            // Centered Brave-style 16pt-rounded native card.
            dialogCard
                .frame(width: cardSize.width, height: cardSize.height)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(palette.cardBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(palette.cardBorder, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(
                    color: Color.black.opacity(palette.isDark ? 0.56 : 0.24),
                    radius: 28,
                    x: 0,
                    y: 12
                )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var dialogCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 1. Header title (left-aligned, 16pt Bold)
            Text(viewModel.dialogTitle)
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(palette.primaryText)
                .padding(.bottom, 18)

            // 2. Name field row (44pt fixed label + 36pt full-width NativeIMETextField)
            formFieldRow(
                label: BookmarkEditorViewModel.localizedText(.fieldName),
                placeholder: viewModel.mode.isBookmarkMode
                    ? BookmarkEditorViewModel.localizedText(.namePlaceholderIconOnly)
                    : BookmarkEditorViewModel.localizedText(.folderNamePlaceholder),
                text: $viewModel.nameText,
                isFocused: $viewModel.isNameFieldFocused,
                autoFocus: true
            )

            // 3. URL field row (shown for Add / Edit Bookmark)
            if viewModel.mode.isBookmarkMode {
                formFieldRow(
                    label: BookmarkEditorViewModel.localizedText(.fieldURL),
                    placeholder: BookmarkEditorViewModel.localizedText(.urlPlaceholder),
                    text: $viewModel.urlText,
                    isFocused: $viewModel.isURLFieldFocused,
                    autoFocus: false
                )
                .padding(.top, 12)
            }

            // Optional inline dismissible validation error (never crashes or gets stuck)
            if let errorText = viewModel.validationError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.errorAccent)
                    Text(errorText)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.errorAccent)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button {
                        viewModel.validationError = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.labelText)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(palette.errorAccent.opacity(0.12))
                )
                .padding(.top, 10)
            }

            // 4. Interactive expandable folder tree container (for Edit/Add Bookmark & Add Folder)
            if viewModel.mode.showsFolderTree {
                folderTreeContainer
                    .padding(.top, 14)
            } else {
                Spacer(minLength: 8)
            }

            // 5. Bottom action bar: left outlined "新資料夾", right outlined "取消" + filled "儲存"
            bottomActionBar
                .padding(.top, 16)
        }
        .padding(.horizontal, 22)
        .padding(.top, 20)
        .padding(.bottom, 18)
    }

    private func formFieldRow(
        label: String,
        placeholder: String,
        text: Binding<String>,
        isFocused: Binding<Bool>,
        autoFocus: Bool
    ) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(palette.labelText)
                .frame(width: 44, alignment: .leading)

            NativeIMETextField(
                placeholder,
                text: text,
                fontSize: 13,
                autoFocus: autoFocus,
                onSubmit: {
                    _ = viewModel.submit()
                },
                onCancel: {
                    viewModel.cancel()
                },
                onFocusChanged: { focused in
                    isFocused.wrappedValue = focused
                }
            )
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity)
            .frame(height: 36)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(palette.surfaceBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isFocused.wrappedValue ? palette.fieldFocusRing : palette.fieldBorder,
                        lineWidth: isFocused.wrappedValue ? 2 : 1
                    )
            )
        }
    }

    private var folderTreeContainer: some View {
        let rows = viewModel.visibleFolderRows
        return ScrollView(.vertical, showsIndicators: true) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { row in
                    folderTreeRowView(row)

                    // Render inline editable new-folder row directly beneath its selected parent.
                    if let inlineParent = viewModel.inlineNewFolderParentPath,
                       inlineParent == row.node.path
                    {
                        inlineNewFolderRow(depth: row.depth + 1)
                    }
                }
            }
            .padding(.vertical, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(palette.surfaceBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.treeBorder, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func folderTreeRowView(_ row: BookmarkEditorFolderRow) -> some View {
        let isSelected = (viewModel.selectedFolderPath == row.node.path)
        let isHovered = (hoveredRowID == row.id)
        let leadingIndent = CGFloat(10 + row.depth * 18)

        return HStack(spacing: 6) {
            if row.hasChildren {
                Button {
                    viewModel.toggleExpand(nodeID: row.id)
                } label: {
                    Image(systemName: row.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(isSelected ? Color.white : palette.secondaryIcon)
                        .frame(width: 14, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                Spacer()
                    .frame(width: 14, height: 24)
            }

            Image(systemName: "folder")
                .font(.system(size: 13.5, weight: .regular))
                .foregroundStyle(isSelected ? Color.white : palette.secondaryIcon)
                .frame(width: 18, alignment: .center)

            Text(row.node.displayName)
                .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                .foregroundStyle(isSelected ? Color.white : palette.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 8)
        }
        .padding(.leading, leadingIndent)
        .padding(.trailing, 10)
        .frame(maxWidth: .infinity)
        .frame(height: 28)
        .background(
            isSelected
                ? palette.selectedRowBackground
                : (isHovered ? palette.hoveredRowBackground : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                hoveredRowID = row.id
            } else if hoveredRowID == row.id {
                hoveredRowID = nil
            }
        }
        .onTapGesture(count: 2) {
            viewModel.selectFolder(path: row.node.path)
            if row.hasChildren {
                viewModel.toggleExpand(nodeID: row.id)
            }
        }
        .onTapGesture {
            viewModel.selectFolder(path: row.node.path)
        }
    }

    private func inlineNewFolderRow(depth: Int) -> some View {
        let leadingIndent = CGFloat(10 + depth * 18)
        return HStack(spacing: 6) {
            Spacer()
                .frame(width: 14, height: 24)

            Image(systemName: "folder")
                .font(.system(size: 13.5, weight: .regular))
                .foregroundStyle(Color.white)
                .frame(width: 18, alignment: .center)

            NativeIMETextField(
                BookmarkEditorViewModel.defaultNewFolderName(),
                text: $viewModel.inlineNewFolderName,
                fontSize: 12.5,
                autoFocus: true,
                onSubmit: {
                    _ = viewModel.commitInlineNewFolder()
                },
                onCancel: {
                    viewModel.cancelInlineNewFolder()
                },
                onFocusChanged: { focused in
                    if !focused && viewModel.isEditingInlineNewFolder {
                        _ = viewModel.commitInlineNewFolder()
                    }
                }
            )
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(palette.surfaceBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(palette.fieldFocusRing, lineWidth: 1.5)
            )

            Spacer(minLength: 8)
        }
        .padding(.leading, leadingIndent)
        .padding(.trailing, 10)
        .frame(maxWidth: .infinity)
        .frame(height: 30)
        .background(palette.selectedRowBackground)
    }

    private var bottomActionBar: some View {
        HStack(spacing: 10) {
            if viewModel.mode.showsNewFolderButton {
                outlinedPillButton(
                    id: "new_folder",
                    title: BookmarkEditorViewModel.localizedText(.newFolderButton)
                ) {
                    viewModel.beginInlineNewFolder()
                }
            }

            Spacer(minLength: 8)

            outlinedPillButton(
                id: "cancel",
                title: BookmarkEditorViewModel.localizedText(.cancelButton),
                minWidth: 74
            ) {
                viewModel.cancel()
            }

            Button {
                _ = viewModel.submit()
            } label: {
                Text(BookmarkEditorViewModel.localizedText(.saveButton))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.saveButtonText)
                    .padding(.horizontal, 18)
                    .frame(minWidth: 76)
                    .frame(height: 32)
                    .background(
                        Capsule(style: .continuous)
                            .fill(palette.saveButtonFill)
                    )
                    .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                hoveredButtonID = hovering ? "save" : (hoveredButtonID == "save" ? nil : hoveredButtonID)
            }
            .opacity(hoveredButtonID == "save" ? 0.90 : 1.0)
        }
    }

    private func outlinedPillButton(
        id: String,
        title: String,
        minWidth: CGFloat? = nil,
        action: @escaping () -> Void
    ) -> some View {
        let isHovered = (hoveredButtonID == id)
        return Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.outlinePillText)
                .padding(.horizontal, 16)
                .frame(minWidth: minWidth)
                .frame(height: 32)
                .background(
                    Capsule(style: .continuous)
                        .fill(isHovered ? palette.outlinePillHoverFill : Color.clear)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(palette.outlinePillBorder, lineWidth: 1)
                )
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoveredButtonID = id
            } else if hoveredButtonID == id {
                hoveredButtonID = nil
            }
        }
    }
}

private extension Color {
    init(bmHex hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}
