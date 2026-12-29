import Foundation

/// Supported local macOS browsers for 30-second one-click bookmark and history migration.
public enum MigrationBrowserKind: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case brave
    case chrome
    case arc
    case safari

    public var id: String { rawValue }

    /// Localized Traditional Chinese display name for Settings UI.
    public var displayName: String {
        switch self {
        case .brave:
            return "Brave 瀏覽器"
        case .chrome:
            return "Google Chrome"
        case .arc:
            return "Arc 瀏覽器"
        case .safari:
            return "Safari 瀏覽器"
        }
    }

    /// SF Symbol name suitable for native macOS SwiftUI / AppKit UI.
    public var symbolName: String {
        switch self {
        case .brave:
            return "shield.lefthalf.filled"
        case .chrome:
            return "globe"
        case .arc:
            return "sparkles.rectangle.stack"
        case .safari:
            return "safari"
        }
    }
}

/// A discovered local browser profile that can be imported into Project Prism.
///
/// Security invariant:
/// Only bookmark, sidebar, and history paths are ever surfaced. Password vaults (`Login Data`),
/// cookie jars (`Cookies`), and autofill databases (`Web Data`) are strictly ignored.
public struct DetectedBrowserProfile: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let browser: MigrationBrowserKind
    public let profileName: String
    public let bookmarksPath: URL?
    public let historyPath: URL?
    public let sidebarPath: URL?
    public let faviconsPath: URL?
    public let requiresFullDiskAccess: Bool

    public init(
        id: String,
        browser: MigrationBrowserKind,
        profileName: String,
        bookmarksPath: URL?,
        historyPath: URL?,
        sidebarPath: URL?,
        requiresFullDiskAccess: Bool,
        faviconsPath: URL? = nil
    ) {
        self.id = id
        self.browser = browser
        self.profileName = profileName
        self.bookmarksPath = bookmarksPath
        self.historyPath = historyPath
        self.sidebarPath = sidebarPath
        self.faviconsPath = faviconsPath
        self.requiresFullDiskAccess = requiresFullDiskAccess
    }

    /// Human-readable label combining browser name and profile name.
    public var displayTitle: String {
        "\(browser.displayName) · \(profileName)"
    }

    /// Whether at least one bookmark, sidebar, or history source path was detected.
    public var hasAnySource: Bool {
        bookmarksPath != nil || historyPath != nil || sidebarPath != nil
    }
}

/// A sanitized bookmark imported from Brave, Chrome, Arc, or Safari.
public struct ImportedBookmark: Sendable, Codable, Equatable {
    public let url: String
    public let title: String
    public let folderPath: [String]
    public let sourceBrowser: MigrationBrowserKind
    public let dateAdded: Date?
    /// Optional explicit `http`/`https` favicon URL discovered from the source browser's `Favicons` DB.
    public let faviconURL: String?
    /// `true` when the user intentionally left the bookmark's name blank in Brave/Chrome to render
    /// as a compact icon-only bookmark on the Bookmarks Bar.
    public let isIconOnly: Bool

    private enum CodingKeys: String, CodingKey {
        case url
        case title
        case folderPath
        case sourceBrowser
        case dateAdded
        case faviconURL
        case isIconOnly
    }

    public init(
        url: String,
        title: String,
        folderPath: [String],
        sourceBrowser: MigrationBrowserKind,
        dateAdded: Date?,
        faviconURL: String? = nil,
        isIconOnly: Bool = false
    ) {
        self.url = url
        self.title = title
        self.folderPath = folderPath
        self.sourceBrowser = sourceBrowser
        self.dateAdded = dateAdded
        self.faviconURL = faviconURL
        self.isIconOnly = isIconOnly
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.url = try container.decode(String.self, forKey: .url)
        self.title = try container.decode(String.self, forKey: .title)
        self.folderPath = try container.decodeIfPresent([String].self, forKey: .folderPath) ?? []
        self.sourceBrowser = try container.decode(MigrationBrowserKind.self, forKey: .sourceBrowser)
        self.dateAdded = try container.decodeIfPresent(Date.self, forKey: .dateAdded)
        self.faviconURL = try container.decodeIfPresent(String.self, forKey: .faviconURL)
        self.isIconOnly = try container.decodeIfPresent(Bool.self, forKey: .isIconOnly) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(url, forKey: .url)
        try container.encode(title, forKey: .title)
        try container.encode(folderPath, forKey: .folderPath)
        try container.encode(sourceBrowser, forKey: .sourceBrowser)
        try container.encodeIfPresent(dateAdded, forKey: .dateAdded)
        try container.encodeIfPresent(faviconURL, forKey: .faviconURL)
        if isIconOnly {
            try container.encode(isIconOnly, forKey: .isIconOnly)
        }
    }
}

/// A sanitized history item imported from Brave, Chrome, Arc, or Safari.
public struct ImportedHistoryEntry: Sendable, Codable, Equatable {
    public let url: String
    public let title: String
    public let visitCount: Int
    public let lastVisitedAt: Date?
    public let sourceBrowser: MigrationBrowserKind

    public init(
        url: String,
        title: String,
        visitCount: Int,
        lastVisitedAt: Date?,
        sourceBrowser: MigrationBrowserKind
    ) {
        self.url = url
        self.title = title
        self.visitCount = visitCount
        self.lastVisitedAt = lastVisitedAt
        self.sourceBrowser = sourceBrowser
    }
}

/// Immutable snapshot of all persisted bookmarks, custom folders, and history entries in `BookmarkHistoryStore`.
public struct BookmarkHistorySnapshot: Sendable, Codable, Equatable {
    public let schemaVersion: Int
    public let updatedAt: Date
    public let bookmarks: [ImportedBookmark]
    public let history: [ImportedHistoryEntry]
    /// Explicitly created bookmark folders (including empty folders not yet containing any bookmarks).
    public let customFolders: [[String]]

    public static let currentSchemaVersion = 1

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case updatedAt
        case bookmarks
        case history
        case customFolders
    }

    public init(
        schemaVersion: Int = BookmarkHistorySnapshot.currentSchemaVersion,
        updatedAt: Date = Date(),
        bookmarks: [ImportedBookmark] = [],
        history: [ImportedHistoryEntry] = [],
        customFolders: [[String]] = []
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.bookmarks = bookmarks
        self.history = history
        self.customFolders = customFolders
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
            ?? Self.currentSchemaVersion
        self.updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
            ?? Date(timeIntervalSince1970: 0)
        self.bookmarks = try container.decodeIfPresent([ImportedBookmark].self, forKey: .bookmarks) ?? []
        self.history = try container.decodeIfPresent([ImportedHistoryEntry].self, forKey: .history) ?? []
        self.customFolders = try container.decodeIfPresent([[String]].self, forKey: .customFolders) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(bookmarks, forKey: .bookmarks)
        try container.encode(history, forKey: .history)
        if !customFolders.isEmpty {
            try container.encode(customFolders, forKey: .customFolders)
        }
    }

    public static var empty: BookmarkHistorySnapshot {
        BookmarkHistorySnapshot(
            schemaVersion: currentSchemaVersion,
            updatedAt: Date(timeIntervalSince1970: 0),
            bookmarks: [],
            history: [],
            customFolders: []
        )
    }
}

/// Result metrics produced after migrating a single detected browser profile.
public struct MigrationReport: Sendable, Equatable {
    public let browser: MigrationBrowserKind
    public let profileName: String
    public let importedBookmarksCount: Int
    public let deduplicatedBookmarksCount: Int
    public let importedHistoryCount: Int
    public let mergedHistoryCount: Int
    public let skippedUnsafeUrlsCount: Int
    public let elapsedMilliseconds: Int
    public let warnings: [String]

    public init(
        browser: MigrationBrowserKind,
        profileName: String,
        importedBookmarksCount: Int,
        deduplicatedBookmarksCount: Int,
        importedHistoryCount: Int,
        mergedHistoryCount: Int = 0,
        skippedUnsafeUrlsCount: Int,
        elapsedMilliseconds: Int,
        warnings: [String]
    ) {
        self.browser = browser
        self.profileName = profileName
        self.importedBookmarksCount = importedBookmarksCount
        self.deduplicatedBookmarksCount = deduplicatedBookmarksCount
        self.importedHistoryCount = importedHistoryCount
        self.mergedHistoryCount = mergedHistoryCount
        self.skippedUnsafeUrlsCount = skippedUnsafeUrlsCount
        self.elapsedMilliseconds = elapsedMilliseconds
        self.warnings = warnings
    }
}

/// Typed, user-presentable errors raised during browser profile discovery, parsing, or storage.
public enum BrowserMigrationError: Error, LocalizedError, Sendable, Equatable {
    case fullDiskAccessRequired(browser: MigrationBrowserKind, path: String, guidance: String)
    case sourceNotFound(browser: MigrationBrowserKind, path: String)
    case forbiddenSensitiveFile(path: String)
    case malformedSource(browser: MigrationBrowserKind, path: String, detail: String)
    case sqliteQueryFailed(browser: MigrationBrowserKind, path: String, exitCode: Int32, stderr: String)
    case storageFailure(path: String, detail: String)

    public var errorDescription: String? {
        switch self {
        case .fullDiskAccessRequired(let browser, let path, let guidance):
            return "無法讀取 \(browser.displayName) 資料（\(path)）：需要 macOS 完整磁碟取用權限。\(guidance)"
        case .sourceNotFound(let browser, let path):
            return "找不到 \(browser.displayName) 的書籤或歷史檔案：\(path)"
        case .forbiddenSensitiveFile(let path):
            return "基於安全紅線，已拒絕存取敏感瀏覽器資料檔：\(path)"
        case .malformedSource(let browser, let path, let detail):
            return "解析 \(browser.displayName) 資料檔失敗（\(path)）：\(detail)"
        case .sqliteQueryFailed(let browser, let path, let exitCode, let stderr):
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "讀取 \(browser.displayName) 歷史資料庫失敗（\(path)，結束碼 \(exitCode)）。"
            }
            return "讀取 \(browser.displayName) 歷史資料庫失敗（\(path)，結束碼 \(exitCode)）：\(trimmed)"
        case .storageFailure(let path, let detail):
            return "寫入 Project Prism 書籤與歷史儲存檔失敗（\(path)）：\(detail)"
        }
    }

    /// Standard Traditional Chinese user guidance for granting macOS Full Disk Access to read Safari data.
    public static func fullDiskAccessGuidance(for browser: MigrationBrowserKind) -> String {
        "請前往「系統設定 → 隱私權與安全性 → 完整磁碟取用權限」，開啟 Project Prism 後再重新匯入 \(browser.displayName) 書籤與歷史。"
    }
}
