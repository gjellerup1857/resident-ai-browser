import Foundation

/// Parses Arc Browser's Chromium `Bookmarks` JSON, `History` SQLite database,
/// and Arc-specific `StorableSidebar.json` (Spaces, Pinned Tabs, Top Apps, and folders).
///
/// Security invariants:
/// - Strictly reads allowlisted `Bookmarks`, `History`, and `StorableSidebar.json` files only.
/// - Filters all URLs through `MigrationURLSanitizer` (`http`/`https` only) and tracks skipped count.
public enum ArcSidebarAndBookmarkParser: Sendable {
    private static let maxParentChainDepth = 64

    /// Parses all available Arc sources (Chromium `Bookmarks`, `StorableSidebar.json`, `History` & `Favicons` SQLite).
    public static func parse(profile: DetectedBrowserProfile) throws -> ParsedBrowserData {
        var combined = try ChromeBookmarkHistoryParser.parseChromiumSources(
            bookmarksPath: profile.bookmarksPath,
            historyPath: profile.historyPath,
            faviconsPath: profile.faviconsPath,
            browser: .arc
        )

        if let sidebarPath = profile.sidebarPath {
            let (sidebarBookmarks, skippedUnsafe) = try parseStorableSidebarFile(at: sidebarPath)
            combined.bookmarks.append(contentsOf: sidebarBookmarks)
            combined.skippedUnsafeUrlsCount += skippedUnsafe
        }

        return combined
    }

    /// Reads and parses Arc's `StorableSidebar.json` from disk.
    public static func parseStorableSidebarFile(
        at url: URL
    ) throws -> (bookmarks: [ImportedBookmark], skippedUnsafeUrlsCount: Int) {
        let data = try MigrationFileSecurity.readAllowedFileData(at: url, browser: .arc)
        return try parseStorableSidebarData(data, sourcePath: url.path)
    }

    /// Parses raw bytes of Arc's `StorableSidebar.json`.
    ///
    /// Handles both Arc's native alternating `[id, object, id, object, ...]` container arrays
    /// and normalized object arrays `[object, ...]`.
    public static func parseStorableSidebarData(
        _ data: Data,
        sourcePath: String = "<memory>"
    ) throws -> (bookmarks: [ImportedBookmark], skippedUnsafeUrlsCount: Int) {
        let rawObject: Any
        do {
            rawObject = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw BrowserMigrationError.malformedSource(
                browser: .arc,
                path: sourcePath,
                detail: "StorableSidebar.json 語法錯誤：\(error.localizedDescription)"
            )
        }

        guard let root = rawObject as? [String: Any] else {
            throw BrowserMigrationError.malformedSource(
                browser: .arc,
                path: sourcePath,
                detail: "StorableSidebar.json 根節點不是 JSON 物件。"
            )
        }

        let sidebarObject = (root["sidebar"] as? [String: Any])
            ?? (root["sidebarSyncState"] as? [String: Any])
            ?? root

        let containersArray = (sidebarObject["containers"] as? [Any]) ?? []
        var bookmarks: [ImportedBookmark] = []
        var skippedUnsafe = 0

        for element in containersArray {
            guard let container = element as? [String: Any] else { continue }
            // Arc places marker objects like `{"global": {}}` alongside container dictionaries.
            guard container["items"] != nil || container["spaces"] != nil else { continue }
            parseSidebarContainer(
                container,
                bookmarks: &bookmarks,
                skippedUnsafe: &skippedUnsafe
            )
        }

        // Also support simplified top-level `items` / `spaces` layouts if `containers` was absent.
        if containersArray.isEmpty && (sidebarObject["items"] != nil || sidebarObject["spaces"] != nil) {
            parseSidebarContainer(
                sidebarObject,
                bookmarks: &bookmarks,
                skippedUnsafe: &skippedUnsafe
            )
        }

        return (bookmarks, skippedUnsafe)
    }

    // MARK: - Container Parsing

    private struct SidebarItem {
        let id: String
        let parentID: String?
        let title: String?
        let savedURL: String?
        let savedTitle: String?
        let createdAt: Date?
        let isTopAppsContainer: Bool
        let spaceContainerID: String?
    }

    private static func parseSidebarContainer(
        _ container: [String: Any],
        bookmarks: inout [ImportedBookmark],
        skippedUnsafe: inout Int
    ) {
        // 1. Index Spaces and map container IDs (pinned/unpinned/topApps) -> folder prefixes.
        var containerPrefixByID: [String: [String]] = [:]
        var spaceNameByID: [String: String] = [:]

        if let rawSpaces = container["spaces"] as? [Any] {
            for (fallbackID, spaceDict) in extractKeyedDictionaries(from: rawSpaces) {
                let spaceID = (spaceDict["id"] as? String) ?? fallbackID
                let rawTitle = (spaceDict["title"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let spaceTitle = (rawTitle?.isEmpty == false ? rawTitle! : "Space")
                if let spaceID {
                    spaceNameByID[spaceID] = spaceTitle
                    containerPrefixByID[spaceID] = ["Arc", spaceTitle]
                }

                if let containerIDs = spaceDict["containerIDs"] as? [Any] {
                    registerSpaceContainerIDs(
                        containerIDs,
                        spaceTitle: spaceTitle,
                        into: &containerPrefixByID
                    )
                }
            }
        }

        if let rawTopApps = container["topAppsContainerIDs"] as? [Any] {
            for entry in rawTopApps {
                if let containerID = entry as? String,
                   !containerID.isEmpty,
                   containerID.lowercased() != "default"
                {
                    containerPrefixByID[containerID] = ["Arc", "Top Apps"]
                }
            }
        }

        // 2. Parse all sidebar items in original order while building a parent lookup table.
        guard let rawItems = container["items"] as? [Any] else { return }
        let extractedItems = extractKeyedDictionaries(from: rawItems)

        var orderedItems: [SidebarItem] = []
        orderedItems.reserveCapacity(extractedItems.count)
        var itemsByID: [String: SidebarItem] = [:]
        itemsByID.reserveCapacity(extractedItems.count)

        for (index, pair) in extractedItems.enumerated() {
            let (fallbackID, dict) = pair
            let itemID = (dict["id"] as? String) ?? fallbackID ?? "arc-item-\(index)"
            let parentID = dict["parentID"] as? String
            let title = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let createdAt = parseArcDate(dict["createdAt"])

            let dataDict = dict["data"] as? [String: Any]
            let tabDict = dataDict?["tab"] as? [String: Any]

            let savedURL = (tabDict?["savedURL"] as? String)
                ?? (tabDict?["url"] as? String)
                ?? (dict["savedURL"] as? String)
                ?? (dict["url"] as? String)

            let savedTitle = (tabDict?["savedTitle"] as? String)
                ?? (tabDict?["title"] as? String)
                ?? (dict["savedTitle"] as? String)

            var isTopAppsContainer = false
            var spaceContainerID: String?
            if let itemContainer = dataDict?["itemContainer"] as? [String: Any],
               let containerType = itemContainer["containerType"] as? [String: Any]
            {
                if containerType["topApps"] != nil {
                    isTopAppsContainer = true
                }
                if let spaceItems = containerType["spaceItems"] as? [String: Any],
                   let sid = spaceItems["_0"] as? String
                {
                    spaceContainerID = sid
                }
            }

            let item = SidebarItem(
                id: itemID,
                parentID: parentID,
                title: (title?.isEmpty == false) ? title : nil,
                savedURL: savedURL,
                savedTitle: savedTitle,
                createdAt: createdAt,
                isTopAppsContainer: isTopAppsContainer,
                spaceContainerID: spaceContainerID
            )
            orderedItems.append(item)
            itemsByID[itemID] = item

            if isTopAppsContainer {
                containerPrefixByID[itemID] = ["Arc", "Top Apps"]
            } else if let sid = spaceContainerID, let spaceTitle = spaceNameByID[sid] {
                if containerPrefixByID[itemID] == nil {
                    containerPrefixByID[itemID] = ["Arc", spaceTitle]
                }
            }
        }

        // 3. Emit sanitized bookmarks with full folder hierarchy (Space / Top Apps / Pinned / Folders).
        for item in orderedItems {
            guard let rawURL = item.savedURL else { continue }
            guard let safeURL = MigrationURLSanitizer.sanitize(rawURL) else {
                skippedUnsafe += 1
                continue
            }

            let title = MigrationURLSanitizer.cleanTitle(
                item.title ?? item.savedTitle,
                fallbackURL: safeURL
            )
            let folderPath = resolveFolderPath(
                for: item,
                itemsByID: itemsByID,
                containerPrefixByID: containerPrefixByID
            )

            bookmarks.append(
                ImportedBookmark(
                    url: safeURL,
                    title: title,
                    folderPath: folderPath,
                    sourceBrowser: .arc,
                    dateAdded: item.createdAt
                )
            )
        }
    }

    private static func registerSpaceContainerIDs(
        _ containerIDs: [Any],
        spaceTitle: String,
        into map: inout [String: [String]]
    ) {
        var pendingRole: String?
        for element in containerIDs {
            guard let str = element as? String, !str.isEmpty else { continue }
            let lower = str.lowercased()
            if lower == "pinned" || lower == "unpinned" {
                pendingRole = lower
                continue
            }
            if pendingRole == "pinned" {
                map[str] = ["Arc", spaceTitle, "Pinned"]
                pendingRole = nil
            } else if pendingRole == "unpinned" {
                map[str] = ["Arc", spaceTitle]
                pendingRole = nil
            } else {
                map[str] = ["Arc", spaceTitle]
            }
        }
    }

    private static func resolveFolderPath(
        for item: SidebarItem,
        itemsByID: [String: SidebarItem],
        containerPrefixByID: [String: [String]]
    ) -> [String] {
        var reversedFolders: [String] = []
        var prefix: [String]?
        var visited: Set<String> = [item.id]
        var currentParentID = item.parentID
        var depth = 0

        while let parentID = currentParentID, depth < maxParentChainDepth {
            depth += 1
            if !visited.insert(parentID).inserted {
                break
            }

            if let mappedPrefix = containerPrefixByID[parentID] {
                prefix = mappedPrefix
                if let parentItem = itemsByID[parentID], let folderTitle = parentItem.title {
                    reversedFolders.append(folderTitle)
                }
                break
            }

            guard let parentItem = itemsByID[parentID] else {
                break
            }

            if let folderTitle = parentItem.title {
                reversedFolders.append(folderTitle)
            }
            currentParentID = parentItem.parentID
        }

        let base = prefix ?? ["Arc"]
        return base + reversedFolders.reversed()
    }

    /// Extracts `(optionalID, dictionary)` pairs from either Arc's alternating `[idString, dict, ...]`
    /// representation or standard `[dict, ...]` JSON arrays.
    private static func extractKeyedDictionaries(from array: [Any]) -> [(String?, [String: Any])] {
        var result: [(String?, [String: Any])] = []
        result.reserveCapacity(array.count / 2 + 1)

        var pendingKey: String?
        for element in array {
            if let key = element as? String {
                pendingKey = key
            } else if let dict = element as? [String: Any] {
                result.append((pendingKey, dict))
                pendingKey = nil
            } else {
                pendingKey = nil
            }
        }
        return result
    }

    private static func parseArcDate(_ rawValue: Any?) -> Date? {
        if let doubleVal = rawValue as? Double {
            return MigrationEpochConverter.dateFromCoreDataSeconds(doubleVal)
        }
        if let numVal = rawValue as? NSNumber {
            return MigrationEpochConverter.dateFromCoreDataSeconds(numVal.doubleValue)
        }
        if let str = rawValue as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if let numeric = Double(trimmed) {
                return MigrationEpochConverter.dateFromCoreDataSeconds(numeric)
            }
            if let parsed = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(trimmed) {
                return parsed
            }
            return try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(trimmed)
        }
        return nil
    }
}
