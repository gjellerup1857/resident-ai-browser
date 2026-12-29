import Foundation

/// Parses Google Chrome, Brave, and Chromium-based Arc `Bookmarks` JSON, `History` SQLite,
/// and read-only `Favicons` SQLite cache databases.
///
/// Security invariants:
/// - Strictly reads allowlisted `Bookmarks`, `History`, and `Favicons` files only (never `Login Data` / `Cookies` / `Web Data`).
/// - Copies SQLite databases (plus optional `-wal`/`-shm`/`-journal`) to a private `0700` temp folder and executes
///   `/usr/bin/sqlite3 -readonly -json` with pure `argv` parameters before cleaning up via `defer`.
/// - Filters out all non-`http`/`https` schemes and tallies `skippedUnsafeUrlsCount`.
public enum ChromeBookmarkHistoryParser: Sendable {
    private static let maxBookmarkDepth = 64
    private static let maxFaviconPayloadBytes = 256 * 1024

    /// Fixed read-only SQL query against Chromium's `urls` table.
    private static let historyQuerySQL = """
        SELECT url, COALESCE(title, '') AS title, visit_count, last_visit_time
        FROM urls
        WHERE url IS NOT NULL AND url != ''
        ORDER BY last_visit_time DESC
        LIMIT 50000;
        """

    /// Fixed read-only SQL query mapping page URLs to icon IDs and sanitized icon URLs in Chromium's `Favicons` DB.
    private static let faviconMappingQuerySQL = """
        SELECT im.page_url AS page_url, im.icon_id AS icon_id, COALESCE(f.url, '') AS icon_url
        FROM icon_mapping im
        JOIN favicons f ON f.id = im.icon_id
        WHERE im.page_url IS NOT NULL AND im.page_url != ''
        LIMIT 100000;
        """

    /// Fixed read-only SQL query selecting the single best bitmap (preferring 32..64px, <= 64 KiB) per `icon_id`.
    private static let faviconBitmapsQuerySQL = """
        WITH ranked AS (
            SELECT
                icon_id,
                hex(image_data) AS image_hex,
                ROW_NUMBER() OVER (
                    PARTITION BY icon_id
                    ORDER BY
                        CASE
                            WHEN width >= 32 AND width <= 64 THEN 0
                            WHEN width >= 16 AND width <= 128 THEN 1
                            ELSE 2
                        END,
                        width DESC,
                        last_updated DESC
                ) AS rn
            FROM favicon_bitmaps
            WHERE image_data IS NOT NULL
              AND length(image_data) > 0
              AND length(image_data) <= 65536
        )
        SELECT icon_id, image_hex
        FROM ranked
        WHERE rn = 1;
        """

    private struct ChromiumHistoryRow: Decodable, Sendable {
        let url: String?
        let title: String?
        let visit_count: LossyInt?
        let last_visit_time: LossyInt64?
    }

    private struct ChromiumFaviconMappingRow: Decodable, Sendable {
        let page_url: String?
        let icon_id: LossyInt64?
        let icon_url: String?
    }

    private struct ChromiumFaviconBitmapRow: Decodable, Sendable {
        let icon_id: LossyInt64?
        let image_hex: String?
    }

    /// Result extracted from a Chromium `Favicons` SQLite database filtered to the imported bookmark set.
    public struct ExtractedFavicons: Sendable {
        public let byPageKey: [String: Data]
        public let byHost: [String: Data]
        public let iconURLByPageKey: [String: String]

        public init(
            byPageKey: [String: Data] = [:],
            byHost: [String: Data] = [:],
            iconURLByPageKey: [String: String] = [:]
        ) {
            self.byPageKey = byPageKey
            self.byHost = byHost
            self.iconURLByPageKey = iconURLByPageKey
        }
    }

    /// Parses all available Chrome/Brave bookmark, history, and favicon sources from a detected profile.
    public static func parse(profile: DetectedBrowserProfile) throws -> ParsedBrowserData {
        try parseChromiumSources(
            bookmarksPath: profile.bookmarksPath,
            historyPath: profile.historyPath,
            faviconsPath: profile.faviconsPath,
            browser: profile.browser
        )
    }

    /// Reusable Chromium parser shared by Brave, Google Chrome, and Arc (`User Data/<Profile>`).
    public static func parseChromiumSources(
        bookmarksPath: URL?,
        historyPath: URL?,
        browser: MigrationBrowserKind
    ) throws -> ParsedBrowserData {
        try parseChromiumSources(
            bookmarksPath: bookmarksPath,
            historyPath: historyPath,
            faviconsPath: nil,
            browser: browser
        )
    }

    /// Reusable Chromium parser supporting optional read-only `Favicons` SQLite cache extraction.
    public static func parseChromiumSources(
        bookmarksPath: URL?,
        historyPath: URL?,
        faviconsPath: URL?,
        browser: MigrationBrowserKind
    ) throws -> ParsedBrowserData {
        var result = ParsedBrowserData()

        if let bookmarksPath {
            let (bookmarks, skippedUnsafe) = try parseBookmarksFile(at: bookmarksPath, browser: browser)
            result.bookmarks.append(contentsOf: bookmarks)
            result.skippedUnsafeUrlsCount += skippedUnsafe
        }

        if let historyPath {
            let (history, skippedUnsafe) = try parseHistoryDatabase(at: historyPath, browser: browser)
            result.history.append(contentsOf: history)
            result.skippedUnsafeUrlsCount += skippedUnsafe
        }

        // Enrich blank-name (icon-only) bookmarks with readable page titles from imported History when available,
        // so tooltips, overflow menus, and the Bookmarks Manager show human-friendly site names instead of raw hosts
        // while preserving `isIconOnly = true` for compact Brave-style bar rendering.
        if !result.bookmarks.isEmpty && !result.history.isEmpty {
            var historyTitleByKey: [String: String] = [:]
            historyTitleByKey.reserveCapacity(result.history.count)
            for entry in result.history {
                guard !MigrationURLSanitizer.isFallbackHostOrURLTitle(entry.title, for: entry.url) else {
                    continue
                }
                let key = MigrationURLSanitizer.normalizedKey(for: entry.url)
                if historyTitleByKey[key] == nil {
                    historyTitleByKey[key] = entry.title
                }
            }

            if !historyTitleByKey.isEmpty {
                result.bookmarks = result.bookmarks.map { bookmark in
                    guard bookmark.isIconOnly,
                          MigrationURLSanitizer.isFallbackHostOrURLTitle(bookmark.title, for: bookmark.url)
                    else {
                        return bookmark
                    }
                    let key = MigrationURLSanitizer.normalizedKey(for: bookmark.url)
                    guard let resolvedTitle = historyTitleByKey[key] else {
                        return bookmark
                    }
                    return ImportedBookmark(
                        url: bookmark.url,
                        title: resolvedTitle,
                        folderPath: bookmark.folderPath,
                        sourceBrowser: bookmark.sourceBrowser,
                        dateAdded: bookmark.dateAdded,
                        faviconURL: bookmark.faviconURL,
                        isIconOnly: bookmark.isIconOnly
                    )
                }
            }
        }

        // Extract cached website favicons strictly for imported bookmarks (best-effort; never blocks bookmark import).
        if let faviconsPath, !result.bookmarks.isEmpty {
            do {
                let extracted = try parseFaviconsDatabase(
                    at: faviconsPath,
                    forBookmarks: result.bookmarks,
                    browser: browser
                )
                result.faviconsByPageKey = extracted.byPageKey
                result.faviconsByHost = extracted.byHost
                result.iconURLByPageKey = extracted.iconURLByPageKey

                if !extracted.iconURLByPageKey.isEmpty {
                    result.bookmarks = result.bookmarks.map { bookmark in
                        guard bookmark.faviconURL == nil else { return bookmark }
                        let key = MigrationURLSanitizer.normalizedKey(for: bookmark.url)
                        guard let iconURL = extracted.iconURLByPageKey[key] else { return bookmark }
                        return ImportedBookmark(
                            url: bookmark.url,
                            title: bookmark.title,
                            folderPath: bookmark.folderPath,
                            sourceBrowser: bookmark.sourceBrowser,
                            dateAdded: bookmark.dateAdded,
                            faviconURL: iconURL,
                            isIconOnly: bookmark.isIconOnly
                        )
                    }
                }
            } catch let error as BrowserMigrationError {
                if case .forbiddenSensitiveFile = error {
                    throw error
                }
                result.warnings.append("未能匯入本機網站圖示快取（\(faviconsPath.lastPathComponent)）：\(error.localizedDescription)")
            } catch {
                result.warnings.append("未能匯入本機網站圖示快取：\(error.localizedDescription)")
            }
        }

        return result
    }

    /// Recursively parses Chromium's `Bookmarks` JSON (`roots.bookmark_bar`, `roots.other`, `roots.synced`).
    public static func parseBookmarksFile(
        at url: URL,
        browser: MigrationBrowserKind = .chrome
    ) throws -> (bookmarks: [ImportedBookmark], skippedUnsafeUrlsCount: Int) {
        let data = try MigrationFileSecurity.readAllowedFileData(at: url, browser: browser)
        return try parseBookmarksData(data, sourcePath: url.path, browser: browser)
    }

    /// Parses raw `Bookmarks` JSON bytes.
    public static func parseBookmarksData(
        _ data: Data,
        sourcePath: String = "<memory>",
        browser: MigrationBrowserKind = .chrome
    ) throws -> (bookmarks: [ImportedBookmark], skippedUnsafeUrlsCount: Int) {
        let rawObject: Any
        do {
            rawObject = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw BrowserMigrationError.malformedSource(
                browser: browser,
                path: sourcePath,
                detail: "Bookmarks JSON 語法錯誤：\(error.localizedDescription)"
            )
        }

        guard let rootDict = rawObject as? [String: Any],
              let roots = rootDict["roots"] as? [String: Any]
        else {
            throw BrowserMigrationError.malformedSource(
                browser: browser,
                path: sourcePath,
                detail: "Bookmarks JSON 缺少 roots 欄位。"
            )
        }

        var bookmarks: [ImportedBookmark] = []
        var skippedUnsafe = 0

        // Standard roots processed in canonical order, plus any additional root dictionaries.
        let canonicalRootOrder: [(key: String, fallbackName: String)] = [
            ("bookmark_bar", "Bookmarks Bar"),
            ("other", "Other Bookmarks"),
            ("synced", "Synced Bookmarks"),
        ]
        var visitedKeys: Set<String> = []

        for (key, fallbackName) in canonicalRootOrder {
            visitedKeys.insert(key)
            if let node = roots[key] as? [String: Any] {
                traverseChromiumBookmarkNode(
                    node,
                    parentPath: [],
                    fallbackFolderName: fallbackName,
                    browser: browser,
                    depth: 0,
                    bookmarks: &bookmarks,
                    skippedUnsafe: &skippedUnsafe
                )
            }
        }

        for key in roots.keys.sorted() where !visitedKeys.contains(key) {
            if let node = roots[key] as? [String: Any] {
                traverseChromiumBookmarkNode(
                    node,
                    parentPath: [],
                    fallbackFolderName: key,
                    browser: browser,
                    depth: 0,
                    bookmarks: &bookmarks,
                    skippedUnsafe: &skippedUnsafe
                )
            }
        }

        return (bookmarks, skippedUnsafe)
    }

    /// Queries a Chromium `History` SQLite database safely via a read-only temporary copy.
    public static func parseHistoryDatabase(
        at url: URL,
        browser: MigrationBrowserKind = .chrome
    ) throws -> (history: [ImportedHistoryEntry], skippedUnsafeUrlsCount: Int) {
        let rows = try ReadOnlySQLiteQueryRunner.queryJSON(
            databaseURL: url,
            sql: historyQuerySQL,
            browser: browser,
            as: ChromiumHistoryRow.self
        )

        var entries: [ImportedHistoryEntry] = []
        entries.reserveCapacity(rows.count)
        var skippedUnsafe = 0

        for row in rows {
            guard let rawURL = row.url else { continue }
            guard let safeURL = MigrationURLSanitizer.sanitize(rawURL) else {
                skippedUnsafe += 1
                continue
            }

            let title = MigrationURLSanitizer.cleanTitle(row.title, fallbackURL: safeURL)
            let visitCount = max(1, row.visit_count?.value ?? 1)
            let lastVisitedAt = row.last_visit_time.flatMap {
                MigrationEpochConverter.dateFromWebKitMicroseconds($0.value)
            }

            entries.append(
                ImportedHistoryEntry(
                    url: safeURL,
                    title: title,
                    visitCount: visitCount,
                    lastVisitedAt: lastVisitedAt,
                    sourceBrowser: browser
                )
            )
        }

        return (entries, skippedUnsafe)
    }

    /// Reads a Chromium/Brave `Favicons` SQLite database via a temporary read-only copy and extracts
    /// cached favicon bitmaps strictly for URLs/hosts present in `bookmarks`.
    public static func parseFaviconsDatabase(
        at url: URL,
        forBookmarks bookmarks: [ImportedBookmark],
        browser: MigrationBrowserKind = .brave
    ) throws -> ExtractedFavicons {
        try MigrationFileSecurity.assertAllowedSourceFile(url)
        guard !bookmarks.isEmpty else {
            return ExtractedFavicons()
        }

        var targetPageKeys = Set<String>()
        var targetHosts = Set<String>()
        targetPageKeys.reserveCapacity(bookmarks.count)
        targetHosts.reserveCapacity(bookmarks.count)

        for bookmark in bookmarks {
            let key = MigrationURLSanitizer.normalizedKey(for: bookmark.url)
            targetPageKeys.insert(key)
            if let host = URLComponents(string: bookmark.url)?.host?.lowercased(), !host.isEmpty {
                targetHosts.insert(host)
            }
        }

        let mappingRows = try ReadOnlySQLiteQueryRunner.queryJSON(
            databaseURL: url,
            sql: faviconMappingQuerySQL,
            browser: browser,
            as: ChromiumFaviconMappingRow.self
        )
        guard !mappingRows.isEmpty else {
            return ExtractedFavicons()
        }

        var iconIDByPageKey: [String: Int64] = [:]
        var iconURLByPageKey: [String: String] = [:]
        var iconIDByHost: [String: Int64] = [:]
        var iconURLByHost: [String: String] = [:]
        var neededIconIDs = Set<Int64>()

        for row in mappingRows {
            guard let rawPageURL = row.page_url,
                  let iconID = row.icon_id?.value,
                  iconID > 0,
                  let safePageURL = MigrationURLSanitizer.sanitize(rawPageURL)
            else {
                continue
            }

            let sanitizedIconURL = row.icon_url.flatMap { MigrationURLSanitizer.sanitize($0) }
            let pageKey = MigrationURLSanitizer.normalizedKey(for: safePageURL)

            if targetPageKeys.contains(pageKey) {
                if iconIDByPageKey[pageKey] == nil {
                    iconIDByPageKey[pageKey] = iconID
                    neededIconIDs.insert(iconID)
                }
                if iconURLByPageKey[pageKey] == nil, let sanitizedIconURL {
                    iconURLByPageKey[pageKey] = sanitizedIconURL
                }
            }

            if let host = URLComponents(string: safePageURL)?.host?.lowercased(),
               targetHosts.contains(host)
            {
                if iconIDByHost[host] == nil {
                    iconIDByHost[host] = iconID
                    neededIconIDs.insert(iconID)
                }
                if iconURLByHost[host] == nil, let sanitizedIconURL {
                    iconURLByHost[host] = sanitizedIconURL
                }
            }
        }

        guard !neededIconIDs.isEmpty else {
            return ExtractedFavicons(iconURLByPageKey: iconURLByPageKey)
        }

        let bitmapRows = try ReadOnlySQLiteQueryRunner.queryJSON(
            databaseURL: url,
            sql: faviconBitmapsQuerySQL,
            browser: browser,
            as: ChromiumFaviconBitmapRow.self
        )

        var bitmapByIconID: [Int64: Data] = [:]
        bitmapByIconID.reserveCapacity(neededIconIDs.count)

        for row in bitmapRows {
            guard let iconID = row.icon_id?.value,
                  neededIconIDs.contains(iconID),
                  let hex = row.image_hex,
                  let decoded = decodeHexData(hex),
                  !decoded.isEmpty,
                  decoded.count <= maxFaviconPayloadBytes
            else {
                continue
            }
            bitmapByIconID[iconID] = decoded
        }

        var byPageKey: [String: Data] = [:]
        var byHost: [String: Data] = [:]
        var resolvedIconURLByPageKey = iconURLByPageKey

        for (pageKey, iconID) in iconIDByPageKey {
            if let data = bitmapByIconID[iconID] {
                byPageKey[pageKey] = data
            }
        }
        for (host, iconID) in iconIDByHost {
            if let data = bitmapByIconID[iconID] {
                byHost[host] = data
            }
        }

        // Fill host-level fallback iconURLs for bookmarks that didn't match an exact page URL.
        for bookmark in bookmarks {
            let pageKey = MigrationURLSanitizer.normalizedKey(for: bookmark.url)
            if resolvedIconURLByPageKey[pageKey] == nil,
               let host = URLComponents(string: bookmark.url)?.host?.lowercased(),
               let hostIconURL = iconURLByHost[host]
            {
                resolvedIconURLByPageKey[pageKey] = hostIconURL
            }
        }

        return ExtractedFavicons(
            byPageKey: byPageKey,
            byHost: byHost,
            iconURLByPageKey: resolvedIconURLByPageKey
        )
    }

    private static func decodeHexData(_ hex: String) -> Data? {
        let utf8 = Array(hex.utf8)
        guard utf8.count >= 2, utf8.count.isMultiple(of: 2) else {
            return nil
        }
        var data = Data()
        data.reserveCapacity(utf8.count / 2)

        var index = 0
        while index < utf8.count {
            guard let hi = hexNibble(utf8[index]),
                  let lo = hexNibble(utf8[index + 1])
            else {
                return nil
            }
            data.append((hi << 4) | lo)
            index += 2
        }
        return data
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: // '0'...'9'
            return byte - 48
        case 65...70: // 'A'...'F'
            return byte - 55
        case 97...102: // 'a'...'f'
            return byte - 87
        default:
            return nil
        }
    }

    // MARK: - Private Recursive Traversal

    private static func traverseChromiumBookmarkNode(
        _ node: [String: Any],
        parentPath: [String],
        fallbackFolderName: String?,
        browser: MigrationBrowserKind,
        depth: Int,
        bookmarks: inout [ImportedBookmark],
        skippedUnsafe: inout Int
    ) {
        guard depth <= maxBookmarkDepth else { return }

        let nodeType = (node["type"] as? String)?.lowercased()
        let cleanedRawName = (node["name"] as? String)?
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if nodeType == "url" || (nodeType == nil && node["url"] is String) {
            guard let rawURL = node["url"] as? String else { return }
            guard let safeURL = MigrationURLSanitizer.sanitize(rawURL) else {
                skippedUnsafe += 1
                return
            }

            let hasExplicitName = (cleanedRawName?.isEmpty == false)
            let title = hasExplicitName
                ? cleanedRawName!
                : MigrationURLSanitizer.cleanTitle(nil, fallbackURL: safeURL)
            let dateAdded = parseWebKitDateAdded(node["date_added"])

            bookmarks.append(
                ImportedBookmark(
                    url: safeURL,
                    title: title,
                    folderPath: parentPath,
                    sourceBrowser: browser,
                    dateAdded: dateAdded,
                    faviconURL: nil,
                    isIconOnly: !hasExplicitName
                )
            )
            return
        }

        if nodeType == "folder" || node["children"] is [Any] {
            var nextPath = parentPath
            if let folderName = (cleanedRawName?.isEmpty == false ? cleanedRawName : fallbackFolderName),
               !folderName.isEmpty
            {
                nextPath.append(folderName)
            }

            if let children = node["children"] as? [[String: Any]] {
                for child in children {
                    traverseChromiumBookmarkNode(
                        child,
                        parentPath: nextPath,
                        fallbackFolderName: nil,
                        browser: browser,
                        depth: depth + 1,
                        bookmarks: &bookmarks,
                        skippedUnsafe: &skippedUnsafe
                    )
                }
            } else if let anyChildren = node["children"] as? [Any] {
                for element in anyChildren {
                    if let childDict = element as? [String: Any] {
                        traverseChromiumBookmarkNode(
                            childDict,
                            parentPath: nextPath,
                            fallbackFolderName: nil,
                            browser: browser,
                            depth: depth + 1,
                            bookmarks: &bookmarks,
                            skippedUnsafe: &skippedUnsafe
                        )
                    }
                }
            }
        }
    }

    private static func parseWebKitDateAdded(_ rawValue: Any?) -> Date? {
        if let str = rawValue as? String {
            return MigrationEpochConverter.dateFromWebKitMicrosecondsString(str)
        }
        if let int64Val = rawValue as? Int64 {
            return MigrationEpochConverter.dateFromWebKitMicroseconds(int64Val)
        }
        if let intVal = rawValue as? Int {
            return MigrationEpochConverter.dateFromWebKitMicroseconds(Int64(intVal))
        }
        if let numVal = rawValue as? NSNumber {
            return MigrationEpochConverter.dateFromWebKitMicroseconds(numVal.int64Value)
        }
        return nil
    }
}
