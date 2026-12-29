import Foundation

/// Parses Safari's `Bookmarks.plist` (Binary and XML property lists) and `History.db` SQLite database.
///
/// Security invariants:
/// - Reads ONLY allowlisted `Bookmarks.plist` and `History.db` files.
/// - Translates `EPERM`/`EACCES` / macOS TCC denials cleanly into
///   `BrowserMigrationError.fullDiskAccessRequired` without crashing.
/// - Converts Safari CoreData timestamps (2001-01-01 epoch) accurately to Foundation `Date`.
public enum SafariPlistAndHistoryParser: Sendable {
    private static let maxBookmarkDepth = 64

    /// Primary O(N log N) query against Safari's `history_items` + `history_visits` tables.
    private static let historyQueryWithVisitCountSQL = """
        WITH ranked_visits AS (
            SELECT
                history_item,
                title,
                MAX(visit_time) OVER (PARTITION BY history_item) AS max_visit_time,
                COUNT(*) OVER (PARTITION BY history_item) AS visit_rows,
                ROW_NUMBER() OVER (
                    PARTITION BY history_item
                    ORDER BY
                        CASE WHEN title IS NOT NULL AND title != '' THEN 0 ELSE 1 END,
                        visit_time DESC,
                        id DESC
                ) AS rn
            FROM history_visits
        )
        SELECT
            hi.url AS url,
            COALESCE(rv.title, '') AS title,
            CASE
                WHEN hi.visit_count IS NOT NULL AND hi.visit_count > 0 THEN hi.visit_count
                WHEN rv.visit_rows IS NOT NULL AND rv.visit_rows > 0 THEN rv.visit_rows
                ELSE 1
            END AS visit_count,
            rv.max_visit_time AS last_visit_time
        FROM history_items hi
        LEFT JOIN ranked_visits rv ON rv.history_item = hi.id AND rv.rn = 1
        WHERE hi.url IS NOT NULL AND hi.url != ''
        ORDER BY rv.max_visit_time DESC
        LIMIT 50000;
        """

    /// Fallback query for Safari databases whose `history_items` schema omits `visit_count`.
    private static let historyQueryFallbackSQL = """
        WITH ranked_visits AS (
            SELECT
                history_item,
                title,
                MAX(visit_time) OVER (PARTITION BY history_item) AS max_visit_time,
                COUNT(*) OVER (PARTITION BY history_item) AS visit_rows,
                ROW_NUMBER() OVER (
                    PARTITION BY history_item
                    ORDER BY
                        CASE WHEN title IS NOT NULL AND title != '' THEN 0 ELSE 1 END,
                        visit_time DESC,
                        id DESC
                ) AS rn
            FROM history_visits
        )
        SELECT
            hi.url AS url,
            COALESCE(rv.title, '') AS title,
            COALESCE(rv.visit_rows, 1) AS visit_count,
            rv.max_visit_time AS last_visit_time
        FROM history_items hi
        LEFT JOIN ranked_visits rv ON rv.history_item = hi.id AND rv.rn = 1
        WHERE hi.url IS NOT NULL AND hi.url != ''
        ORDER BY rv.max_visit_time DESC
        LIMIT 50000;
        """

    private struct SafariHistoryRow: Decodable, Sendable {
        let url: String?
        let title: String?
        let visit_count: LossyInt?
        let last_visit_time: LossyDouble?
    }

    /// Parses all available Safari bookmark and history sources from a detected profile.
    public static func parse(profile: DetectedBrowserProfile) throws -> ParsedBrowserData {
        var result = ParsedBrowserData()

        if let bookmarksPath = profile.bookmarksPath {
            let (bookmarks, skippedUnsafe) = try parseBookmarksPlist(at: bookmarksPath)
            result.bookmarks.append(contentsOf: bookmarks)
            result.skippedUnsafeUrlsCount += skippedUnsafe
        }

        if let historyPath = profile.historyPath {
            let (history, skippedUnsafe) = try parseHistoryDatabase(at: historyPath)
            result.history.append(contentsOf: history)
            result.skippedUnsafeUrlsCount += skippedUnsafe
        }

        return result
    }

    /// Reads and recursively parses Safari's Binary or XML `Bookmarks.plist`.
    public static func parseBookmarksPlist(
        at url: URL
    ) throws -> (bookmarks: [ImportedBookmark], skippedUnsafeUrlsCount: Int) {
        let data = try MigrationFileSecurity.readAllowedFileData(at: url, browser: .safari)
        return try parseBookmarksPlistData(data, sourcePath: url.path)
    }

    /// Parses raw Binary or XML `Bookmarks.plist` bytes.
    public static func parseBookmarksPlistData(
        _ data: Data,
        sourcePath: String = "<memory>"
    ) throws -> (bookmarks: [ImportedBookmark], skippedUnsafeUrlsCount: Int) {
        let plistObject: Any
        do {
            plistObject = try PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            )
        } catch {
            throw BrowserMigrationError.malformedSource(
                browser: .safari,
                path: sourcePath,
                detail: "Bookmarks.plist 解析失敗：\(error.localizedDescription)"
            )
        }

        guard let rootDict = plistObject as? [String: Any] else {
            throw BrowserMigrationError.malformedSource(
                browser: .safari,
                path: sourcePath,
                detail: "Bookmarks.plist 根節點不是字典。"
            )
        }

        var bookmarks: [ImportedBookmark] = []
        var skippedUnsafe = 0

        traverseSafariBookmarkNode(
            rootDict,
            parentPath: [],
            isRoot: true,
            depth: 0,
            bookmarks: &bookmarks,
            skippedUnsafe: &skippedUnsafe
        )

        return (bookmarks, skippedUnsafe)
    }

    /// Queries Safari's `History.db` safely via a temporary read-only copy.
    public static func parseHistoryDatabase(
        at url: URL
    ) throws -> (history: [ImportedHistoryEntry], skippedUnsafeUrlsCount: Int) {
        let rows: [SafariHistoryRow]
        do {
            rows = try ReadOnlySQLiteQueryRunner.queryJSON(
                databaseURL: url,
                sql: historyQueryWithVisitCountSQL,
                browser: .safari,
                as: SafariHistoryRow.self
            )
        } catch BrowserMigrationError.sqliteQueryFailed(_, _, _, let stderr)
            where stderr.lowercased().contains("no such column")
        {
            rows = try ReadOnlySQLiteQueryRunner.queryJSON(
                databaseURL: url,
                sql: historyQueryFallbackSQL,
                browser: .safari,
                as: SafariHistoryRow.self
            )
        }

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
            let lastVisitedAt = MigrationEpochConverter.dateFromCoreDataSeconds(row.last_visit_time?.value)

            entries.append(
                ImportedHistoryEntry(
                    url: safeURL,
                    title: title,
                    visitCount: visitCount,
                    lastVisitedAt: lastVisitedAt,
                    sourceBrowser: .safari
                )
            )
        }

        return (entries, skippedUnsafe)
    }

    // MARK: - Private Recursive Traversal

    private static func traverseSafariBookmarkNode(
        _ node: [String: Any],
        parentPath: [String],
        isRoot: Bool,
        depth: Int,
        bookmarks: inout [ImportedBookmark],
        skippedUnsafe: inout Int
    ) {
        guard depth <= maxBookmarkDepth else { return }

        let bookmarkType = node["WebBookmarkType"] as? String

        if bookmarkType == "WebBookmarkTypeLeaf" {
            guard let rawURL = node["URLString"] as? String else { return }
            guard let safeURL = MigrationURLSanitizer.sanitize(rawURL) else {
                skippedUnsafe += 1
                return
            }

            let uriDict = node["URIDictionary"] as? [String: Any]
            let rawTitle = (uriDict?["title"] as? String) ?? (node["Title"] as? String)
            let title = MigrationURLSanitizer.cleanTitle(rawTitle, fallbackURL: safeURL)

            let readingList = node["ReadingList"] as? [String: Any]
            let dateAdded = (readingList?["DateAdded"] as? Date)
                ?? (node["DateAdded"] as? Date)

            bookmarks.append(
                ImportedBookmark(
                    url: safeURL,
                    title: title,
                    folderPath: parentPath,
                    sourceBrowser: .safari,
                    dateAdded: dateAdded
                )
            )
            return
        }

        if bookmarkType == "WebBookmarkTypeList" || node["Children"] is [Any] {
            var nextPath = parentPath
            if !isRoot,
               let rawTitle = (node["Title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawTitle.isEmpty
            {
                nextPath.append(rawTitle)
            }

            if let children = node["Children"] as? [[String: Any]] {
                for child in children {
                    traverseSafariBookmarkNode(
                        child,
                        parentPath: nextPath,
                        isRoot: false,
                        depth: depth + 1,
                        bookmarks: &bookmarks,
                        skippedUnsafe: &skippedUnsafe
                    )
                }
            } else if let anyChildren = node["Children"] as? [Any] {
                for element in anyChildren {
                    if let childDict = element as? [String: Any] {
                        traverseSafariBookmarkNode(
                            childDict,
                            parentPath: nextPath,
                            isRoot: false,
                            depth: depth + 1,
                            bookmarks: &bookmarks,
                            skippedUnsafe: &skippedUnsafe
                        )
                    }
                }
            }
        }
    }
}
