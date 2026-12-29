import Darwin
import Foundation
import os

/// Deduplicating, thread-safe, `0600` atomic JSON store for imported bookmarks and browsing history.
///
/// Persists to `<dataDir>/bookmarks-history.json` using POSIX
/// `O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW` + `fchmod(0o600)` + `fsync` + `rename`.
public final class BookmarkHistoryStore: Sendable {
    public struct MergeOutcome: Sendable, Equatable {
        public let importedBookmarksCount: Int
        public let deduplicatedBookmarksCount: Int
        public let importedHistoryCount: Int
        public let mergedHistoryCount: Int
        public let skippedUnsafeUrlsCount: Int

        public init(
            importedBookmarksCount: Int,
            deduplicatedBookmarksCount: Int,
            importedHistoryCount: Int,
            mergedHistoryCount: Int,
            skippedUnsafeUrlsCount: Int
        ) {
            self.importedBookmarksCount = importedBookmarksCount
            self.deduplicatedBookmarksCount = deduplicatedBookmarksCount
            self.importedHistoryCount = importedHistoryCount
            self.mergedHistoryCount = mergedHistoryCount
            self.skippedUnsafeUrlsCount = skippedUnsafeUrlsCount
        }
    }

    private struct StoreState: Sendable {
        var bookmarkOrder: [String] = []
        var bookmarksByKey: [String: ImportedBookmark] = [:]
        var historyOrder: [String] = []
        var historyByKey: [String: ImportedHistoryEntry] = [:]
        var customFolders: [[String]] = []
        var updatedAt: Date = Date(timeIntervalSince1970: 0)
        var bookmarksVersion: UInt64 = 1
        var historyVersion: UInt64 = 1
    }

    private struct PendingPersistState: @unchecked Sendable {
        var workItem: DispatchWorkItem?
        var isDirty: Bool = false
    }

    public static let defaultFileName = "bookmarks-history.json"

    /// On-disk JSON destination (`nil` when initialized in `:memory:` mode).
    public let storageURL: URL?
    private let stateLock = OSAllocatedUnfairLock<StoreState>(initialState: StoreState())
    private let persistStateLock = OSAllocatedUnfairLock<PendingPersistState>(initialState: PendingPersistState())
    private let persistenceQueue = DispatchQueue(
        label: "com.projectprism.bookmark-history.persist",
        qos: .utility
    )

    /// Stable process-local identity token used in `BookmarkHistoryBroadcast` notifications
    /// so the originating window can skip redundant 27 MB `reloadFromDisk()` round-trips.
    public var storeIdentity: UInt {
        UInt(bitPattern: ObjectIdentifier(self))
    }

    /// Monotonically increasing version counter bumped whenever bookmarks, folders, or favicons mutate.
    public var bookmarksVersion: UInt64 {
        stateLock.withLock { $0.bookmarksVersion }
    }

    /// Monotonically increasing version counter bumped whenever browsing history entries mutate.
    public var historyVersion: UInt64 {
        stateLock.withLock { $0.historyVersion }
    }

    /// O(1) combined version tuple used by Omnibox suggestion caches to detect mutations without copying arrays.
    public var dataVersion: (bookmarks: UInt64, history: UInt64) {
        stateLock.withLock { ($0.bookmarksVersion, $0.historyVersion) }
    }

    /// On-disk directory for migrated website favicon bitmaps alongside `bookmarks-history.json`
    /// (`nil` when initialized in `:memory:` mode).
    public var faviconsDirectoryURL: URL? {
        storageURL?.deletingLastPathComponent().appendingPathComponent("favicons", isDirectory: true)
    }

    /// Default macOS Application Support directory for Prism's migrated bookmarks and history.
    public static func defaultDataDirectory() -> URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("com.projectprism.browser.macos", isDirectory: true)
            .appendingPathComponent("migration", isDirectory: true)
    }

    /// Initializes the store backed by `<dataDirectory>/bookmarks-history.json`.
    public convenience init(dataDirectory: URL = BookmarkHistoryStore.defaultDataDirectory()) {
        self.init(storageURL: dataDirectory.appendingPathComponent(Self.defaultFileName))
    }

    /// Convenience initializer accepting a string directory path (supports `":memory:"` and `nil`).
    public convenience init(dataDirectoryPath: String?) {
        if let raw = dataDirectoryPath?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            if raw == ":memory:" {
                self.init(storageURL: nil)
                return
            }
            self.init(dataDirectory: URL(fileURLWithPath: raw, isDirectory: true))
        } else {
            self.init(dataDirectory: Self.defaultDataDirectory())
        }
    }

    /// Initializes the store at an explicit file URL (or `nil` for pure in-memory operation).
    public init(storageURL: URL?) {
        self.storageURL = storageURL
        try? reloadFromDisk()
    }

    deinit {
        flushPendingPersistence()
    }

    /// Returns a point-in-time snapshot of all stored bookmarks, custom folders, and history entries.
    public func snapshot() -> BookmarkHistorySnapshot {
        stateLock.withLock { state in
            Self.makeSnapshot(from: state)
        }
    }

    /// Lightweight O(1) lookup checking whether `rawURL` is bookmarked without copying history entries.
    public func containsBookmark(url rawURL: String) -> Bool {
        guard let safeURL = MigrationURLSanitizer.sanitize(rawURL) else {
            return false
        }
        let key = MigrationURLSanitizer.normalizedKey(for: safeURL)
        return stateLock.withLock { state in
            state.bookmarksByKey[key] != nil
        }
    }

    /// Lightweight snapshot containing ONLY bookmarks, custom folders, and the monotonic `bookmarksVersion`
    /// (skips copying tens of thousands of browsing history entries on UI hot paths).
    public func bookmarksBarSnapshot() -> (bookmarks: [ImportedBookmark], customFolders: [[String]], version: UInt64) {
        stateLock.withLock { state in
            let bookmarks = state.bookmarkOrder.compactMap { state.bookmarksByKey[$0] }
            return (bookmarks: bookmarks, customFolders: state.customFolders, version: state.bookmarksVersion)
        }
    }

    /// Snapshot tailored for Omnibox search index builds: skips copying tens of thousands of history
    /// entries completely when `includeHistory == false` (incognito mode) and returns exact version stamps.
    public func omniboxSourceSnapshot(
        includeHistory: Bool
    ) -> (bookmarks: [ImportedBookmark], history: [ImportedHistoryEntry], bookmarksVersion: UInt64, historyVersion: UInt64) {
        stateLock.withLock { state in
            let bookmarks = state.bookmarkOrder.compactMap { state.bookmarksByKey[$0] }
            let history = includeHistory
                ? state.historyOrder.compactMap { state.historyByKey[$0] }
                : []
            return (
                bookmarks: bookmarks,
                history: history,
                bookmarksVersion: state.bookmarksVersion,
                historyVersion: state.historyVersion
            )
        }
    }

    /// Returns up to `limit` most-recently-visited history entries without sorting tens of thousands of records.
    public func recentHistory(limit: Int) -> [ImportedHistoryEntry] {
        guard limit > 0 else { return [] }
        return stateLock.withLock { state in
            let total = state.historyOrder.count
            guard total > 0 else { return [] }
            if total <= limit * 4 {
                let all = state.historyOrder.compactMap { state.historyByKey[$0] }
                return Array(all.sorted { ($0.lastVisitedAt ?? .distantPast) > ($1.lastVisitedAt ?? .distantPast) }.prefix(limit))
            }
            var top: [ImportedHistoryEntry] = []
            top.reserveCapacity(limit + 1)
            var minTimestamp: Date = .distantPast
            for key in state.historyOrder {
                guard let entry = state.historyByKey[key] else { continue }
                let ts = entry.lastVisitedAt ?? .distantPast
                if top.count < limit {
                    top.append(entry)
                    if top.count == limit {
                        top.sort { ($0.lastVisitedAt ?? .distantPast) > ($1.lastVisitedAt ?? .distantPast) }
                        minTimestamp = top.last?.lastVisitedAt ?? .distantPast
                    }
                } else if ts > minTimestamp {
                    top.append(entry)
                    top.sort { ($0.lastVisitedAt ?? .distantPast) > ($1.lastVisitedAt ?? .distantPast) }
                    top.removeLast()
                    minTimestamp = top.last?.lastVisitedAt ?? .distantPast
                }
            }
            if top.count < limit {
                top.sort { ($0.lastVisitedAt ?? .distantPast) > ($1.lastVisitedAt ?? .distantPast) }
            }
            return top
        }
    }

    /// Synchronously flushes any coalesced background disk write queued by `recordVisitAsync` / `updateFaviconURLAsync`.
    public func flushPendingPersistence() {
        guard let storageURL else { return }
        let shouldWrite: Bool = persistStateLock.withLock { state in
            state.workItem?.cancel()
            state.workItem = nil
            let dirty = state.isDirty
            state.isDirty = false
            return dirty
        }
        guard shouldWrite else { return }
        let latest = snapshot()
        persistenceQueue.sync {
            try? Self.persistSnapshotToDisk(latest, destinationURL: storageURL)
        }
    }

    private func persistSynchronously(_ snapshot: BookmarkHistorySnapshot) throws {
        guard let storageURL else { return }
        persistStateLock.withLock { state in
            state.workItem?.cancel()
            state.workItem = nil
            state.isDirty = false
        }
        try persistenceQueue.sync {
            try Self.persistSnapshotToDisk(snapshot, destinationURL: storageURL)
        }
    }

    private func scheduleCoalescedBackgroundPersist(delaySeconds: TimeInterval = 1.5) {
        guard let storageURL else { return }
        persistStateLock.withLock { state in
            state.isDirty = true
            state.workItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let stillDirty: Bool = self.persistStateLock.withLock { s in
                    let dirty = s.isDirty
                    s.isDirty = false
                    s.workItem = nil
                    return dirty
                }
                guard stillDirty else { return }
                let latest = self.snapshot()
                try? Self.persistSnapshotToDisk(latest, destinationURL: storageURL)
            }
            state.workItem = item
            persistenceQueue.asyncAfter(deadline: .now() + delaySeconds, execute: item)
        }
    }

    /// Merges sanitized bookmarks and history entries into the store, deduplicating by normalized URL,
    /// accumulating history `visitCount` and keeping the latest `lastVisitedAt`, then atomically persists `0600`.
    @discardableResult
    public func merge(
        bookmarks incomingBookmarks: [ImportedBookmark],
        history incomingHistory: [ImportedHistoryEntry]
    ) throws -> MergeOutcome {
        let (outcome, snapshotToPersist): (MergeOutcome, BookmarkHistorySnapshot) = stateLock.withLock { state in
            var importedBookmarksCount = 0
            var deduplicatedBookmarksCount = 0
            var importedHistoryCount = 0
            var mergedHistoryCount = 0
            var skippedUnsafeUrlsCount = 0

            for bookmark in incomingBookmarks {
                guard let safeURL = MigrationURLSanitizer.sanitize(bookmark.url) else {
                    skippedUnsafeUrlsCount += 1
                    continue
                }
                let key = MigrationURLSanitizer.normalizedKey(for: safeURL)
                let sanitizedBookmark = ImportedBookmark(
                    url: safeURL,
                    title: MigrationURLSanitizer.cleanTitle(bookmark.title, fallbackURL: safeURL),
                    folderPath: bookmark.folderPath,
                    sourceBrowser: bookmark.sourceBrowser,
                    dateAdded: bookmark.dateAdded,
                    faviconURL: bookmark.faviconURL.flatMap { MigrationURLSanitizer.sanitize($0) },
                    isIconOnly: bookmark.isIconOnly
                )

                if let existing = state.bookmarksByKey[key] {
                    if let upgraded = Self.upgradeExistingBookmark(existing: existing, incoming: sanitizedBookmark) {
                        state.bookmarksByKey[key] = upgraded
                    }
                    deduplicatedBookmarksCount += 1
                    continue
                }

                state.bookmarksByKey[key] = sanitizedBookmark
                state.bookmarkOrder.append(key)
                importedBookmarksCount += 1
            }

            for entry in incomingHistory {
                guard let safeURL = MigrationURLSanitizer.sanitize(entry.url) else {
                    skippedUnsafeUrlsCount += 1
                    continue
                }
                let key = MigrationURLSanitizer.normalizedKey(for: safeURL)
                let normalizedVisits = max(1, entry.visitCount)
                let cleanTitle = MigrationURLSanitizer.cleanTitle(entry.title, fallbackURL: safeURL)

                if let existing = state.historyByKey[key] {
                    let (sumVisits, overflow) = existing.visitCount.addingReportingOverflow(normalizedVisits)
                    let mergedVisits = overflow ? Int.max : sumVisits
                    let latestVisitedAt = Self.latestDate(existing.lastVisitedAt, entry.lastVisitedAt)
                    let mergedTitle = existing.title.isEmpty ? cleanTitle : existing.title

                    state.historyByKey[key] = ImportedHistoryEntry(
                        url: existing.url,
                        title: mergedTitle,
                        visitCount: mergedVisits,
                        lastVisitedAt: latestVisitedAt,
                        sourceBrowser: existing.sourceBrowser
                    )
                    mergedHistoryCount += 1
                } else {
                    let sanitizedEntry = ImportedHistoryEntry(
                        url: safeURL,
                        title: cleanTitle,
                        visitCount: normalizedVisits,
                        lastVisitedAt: entry.lastVisitedAt,
                        sourceBrowser: entry.sourceBrowser
                    )
                    state.historyByKey[key] = sanitizedEntry
                    state.historyOrder.append(key)
                    importedHistoryCount += 1
                }
            }

            state.updatedAt = Date()
            if importedBookmarksCount > 0 || deduplicatedBookmarksCount > 0 {
                state.bookmarksVersion &+= 1
            }
            if importedHistoryCount > 0 || mergedHistoryCount > 0 {
                state.historyVersion &+= 1
            }

            let currentSnapshot = Self.makeSnapshot(from: state)
            let result = MergeOutcome(
                importedBookmarksCount: importedBookmarksCount,
                deduplicatedBookmarksCount: deduplicatedBookmarksCount,
                importedHistoryCount: importedHistoryCount,
                mergedHistoryCount: mergedHistoryCount,
                skippedUnsafeUrlsCount: skippedUnsafeUrlsCount
            )
            return (result, currentSnapshot)
        }

        try persistSynchronously(snapshotToPersist)

        return outcome
    }

    /// Removes a single persisted bookmark matching the normalized `url` key and atomically persists `0600`.
    /// Returns `true` if a matching bookmark existed and was removed.
    @discardableResult
    public func removeBookmark(url: String) throws -> Bool {
        guard let safeURL = MigrationURLSanitizer.sanitize(url) else {
            return false
        }
        let key = MigrationURLSanitizer.normalizedKey(for: safeURL)

        let snapshotToPersist: BookmarkHistorySnapshot? = stateLock.withLock { state in
            guard state.bookmarksByKey.removeValue(forKey: key) != nil else {
                return nil
            }
            state.bookmarkOrder.removeAll { $0 == key }
            state.updatedAt = Date()
            state.bookmarksVersion &+= 1
            return Self.makeSnapshot(from: state)
        }

        guard let snapshotToPersist else {
            return false
        }

        try persistSynchronously(snapshotToPersist)
        return true
    }

    /// Adds (or updates if normalized URL already exists) a single sanitized bookmark and persists `0600`.
    /// When `title` is left blank, marks `isIconOnly = true` (unless explicitly overridden) and falls back
    /// to the URL host for non-bar displays.
    @discardableResult
    public func addBookmark(
        url: String,
        title: String,
        folderPath: [String],
        sourceBrowser: MigrationBrowserKind = .brave,
        faviconURL: String? = nil,
        isIconOnly: Bool? = nil
    ) throws -> ImportedBookmark? {
        guard let safeURL = MigrationURLSanitizer.sanitize(url) else {
            return nil
        }
        let key = MigrationURLSanitizer.normalizedKey(for: safeURL)
        let cleanedRawTitle = Self.cleanSingleLine(title)
        let resolvedIsIconOnly = isIconOnly ?? cleanedRawTitle.isEmpty
        let resolvedTitle = cleanedRawTitle.isEmpty
            ? MigrationURLSanitizer.cleanTitle(nil, fallbackURL: safeURL)
            : cleanedRawTitle
        let cleanedFolderPath = Self.cleanFolderPath(folderPath)
        let safeFaviconURL = faviconURL.flatMap { MigrationURLSanitizer.sanitize($0) }

        let (saved, snapshotToPersist): (ImportedBookmark, BookmarkHistorySnapshot) = stateLock.withLock { state in
            let existing = state.bookmarksByKey[key]
            let entry = ImportedBookmark(
                url: safeURL,
                title: resolvedTitle,
                folderPath: cleanedFolderPath,
                sourceBrowser: existing?.sourceBrowser ?? sourceBrowser,
                dateAdded: existing?.dateAdded ?? Date(),
                faviconURL: safeFaviconURL ?? existing?.faviconURL,
                isIconOnly: resolvedIsIconOnly
            )
            state.bookmarksByKey[key] = entry
            if existing == nil {
                state.bookmarkOrder.append(key)
            }
            state.updatedAt = Date()
            state.bookmarksVersion &+= 1
            return (entry, Self.makeSnapshot(from: state))
        }

        try persistSynchronously(snapshotToPersist)
        return saved
    }

    /// Updates an existing bookmark's title, URL, and folder path in place (preserving sibling order)
    /// and atomically persists `0600`. Leaving `newTitle` blank enables compact `isIconOnly` display.
    @discardableResult
    public func updateBookmark(
        originalURL: String,
        newTitle: String,
        newURL: String,
        newFolderPath: [String],
        isIconOnly: Bool? = nil
    ) throws -> ImportedBookmark? {
        guard let safeOriginal = MigrationURLSanitizer.sanitize(originalURL),
              let safeNewURL = MigrationURLSanitizer.sanitize(newURL)
        else {
            return nil
        }

        let oldKey = MigrationURLSanitizer.normalizedKey(for: safeOriginal)
        let newKey = MigrationURLSanitizer.normalizedKey(for: safeNewURL)
        let cleanedTitleInput = Self.cleanSingleLine(newTitle)
        let cleanedFolderPath = Self.cleanFolderPath(newFolderPath)

        let (updatedBookmark, snapshotToPersist): (ImportedBookmark?, BookmarkHistorySnapshot?) = stateLock.withLock { state in
            guard let existing = state.bookmarksByKey[oldKey] else {
                return (nil, nil)
            }

            let resolvedIsIconOnly = isIconOnly ?? cleanedTitleInput.isEmpty
            let resolvedTitle: String
            if !cleanedTitleInput.isEmpty {
                resolvedTitle = cleanedTitleInput
            } else if oldKey == newKey, !MigrationURLSanitizer.isFallbackHostOrURLTitle(existing.title, for: existing.url) {
                resolvedTitle = existing.title
            } else {
                resolvedTitle = MigrationURLSanitizer.cleanTitle(nil, fallbackURL: safeNewURL)
            }

            let updated = ImportedBookmark(
                url: safeNewURL,
                title: resolvedTitle,
                folderPath: cleanedFolderPath,
                sourceBrowser: existing.sourceBrowser,
                dateAdded: existing.dateAdded,
                faviconURL: (oldKey == newKey) ? existing.faviconURL : nil,
                isIconOnly: resolvedIsIconOnly
            )

            if oldKey == newKey {
                state.bookmarksByKey[oldKey] = updated
            } else {
                state.bookmarksByKey.removeValue(forKey: oldKey)
                let hadTargetKey = (state.bookmarksByKey[newKey] != nil)
                state.bookmarksByKey[newKey] = updated
                if let oldIndex = state.bookmarkOrder.firstIndex(of: oldKey) {
                    if hadTargetKey {
                        state.bookmarkOrder.remove(at: oldIndex)
                    } else {
                        state.bookmarkOrder[oldIndex] = newKey
                    }
                } else if !hadTargetKey {
                    state.bookmarkOrder.append(newKey)
                }
            }

            state.updatedAt = Date()
            state.bookmarksVersion &+= 1
            return (updated, Self.makeSnapshot(from: state))
        }

        if let snapshotToPersist {
            try persistSynchronously(snapshotToPersist)
        }
        return updatedBookmark
    }

    /// Backfills or updates the sanitized `faviconURL` for stored bookmarks matching `pageURL`
    /// (exact normalized URL match, or same host when the bookmark currently lacks a `faviconURL`).
    ///
    /// Performs zero disk writes and zero notifications when no stored bookmark actually changes.
    /// Returns `true` if at least one bookmark was updated and persisted.
    @discardableResult
    public func updateFaviconURL(
        _ faviconURL: String,
        forPageURL pageURL: String,
        notificationCenter: NotificationCenter = .default
    ) -> Bool {
        guard let safeFaviconURL = MigrationURLSanitizer.sanitize(faviconURL),
              let safePageURL = MigrationURLSanitizer.sanitize(pageURL)
        else {
            return false
        }

        let targetKey = MigrationURLSanitizer.normalizedKey(for: safePageURL)
        let targetHost = URL(string: safePageURL)?.host?.lowercased()

        let snapshotToPersist: BookmarkHistorySnapshot? = stateLock.withLock { state in
            var didMutate = false

            for key in state.bookmarkOrder {
                guard let existing = state.bookmarksByKey[key] else { continue }
                let isExactMatch = (key == targetKey)
                let isHostBackfill: Bool
                if !isExactMatch,
                   existing.faviconURL == nil,
                   let targetHost,
                   let existingHost = URL(string: existing.url)?.host?.lowercased(),
                   existingHost == targetHost
                {
                    isHostBackfill = true
                } else {
                    isHostBackfill = false
                }

                guard isExactMatch || isHostBackfill else { continue }
                if existing.faviconURL == safeFaviconURL {
                    continue
                }

                state.bookmarksByKey[key] = ImportedBookmark(
                    url: existing.url,
                    title: existing.title,
                    folderPath: existing.folderPath,
                    sourceBrowser: existing.sourceBrowser,
                    dateAdded: existing.dateAdded,
                    faviconURL: safeFaviconURL,
                    isIconOnly: existing.isIconOnly
                )
                didMutate = true
            }

            guard didMutate else { return nil }
            state.updatedAt = Date()
            state.bookmarksVersion &+= 1
            return Self.makeSnapshot(from: state)
        }

        guard let snapshotToPersist else {
            return false
        }
        try? persistSynchronously(snapshotToPersist)
        BookmarkHistoryBroadcast.postDidChange(center: notificationCenter, sourceStoreID: storeIdentity)
        return true
    }

    /// Non-blocking variant of `updateFaviconURL` for live browser main-thread hot paths:
    /// updates in-memory bookmarks immediately, coalesces 27 MB JSON persistence onto a background
    /// utility queue, and tags the broadcast with `storeIdentity` to avoid redundant `reloadFromDisk()`.
    @discardableResult
    public func updateFaviconURLAsync(
        _ faviconURL: String,
        forPageURL pageURL: String,
        notificationCenter: NotificationCenter = .default
    ) -> Bool {
        guard let safeFaviconURL = MigrationURLSanitizer.sanitize(faviconURL),
              let safePageURL = MigrationURLSanitizer.sanitize(pageURL)
        else {
            return false
        }

        let targetKey = MigrationURLSanitizer.normalizedKey(for: safePageURL)
        let targetHost = URL(string: safePageURL)?.host?.lowercased()

        let didMutate: Bool = stateLock.withLock { state in
            var mutated = false
            for key in state.bookmarkOrder {
                guard let existing = state.bookmarksByKey[key] else { continue }
                let isExactMatch = (key == targetKey)
                let isHostBackfill: Bool
                if !isExactMatch,
                   existing.faviconURL == nil,
                   let targetHost,
                   let existingHost = URL(string: existing.url)?.host?.lowercased(),
                   existingHost == targetHost
                {
                    isHostBackfill = true
                } else {
                    isHostBackfill = false
                }
                guard isExactMatch || isHostBackfill else { continue }
                if existing.faviconURL == safeFaviconURL {
                    continue
                }
                state.bookmarksByKey[key] = ImportedBookmark(
                    url: existing.url,
                    title: existing.title,
                    folderPath: existing.folderPath,
                    sourceBrowser: existing.sourceBrowser,
                    dateAdded: existing.dateAdded,
                    faviconURL: safeFaviconURL,
                    isIconOnly: existing.isIconOnly
                )
                mutated = true
            }
            if mutated {
                state.updatedAt = Date()
                state.bookmarksVersion &+= 1
            }
            return mutated
        }

        guard didMutate else { return false }
        scheduleCoalescedBackgroundPersist(delaySeconds: 1.5)
        BookmarkHistoryBroadcast.postDidChange(center: notificationCenter, sourceStoreID: storeIdentity)
        return true
    }

    /// Creates and persists a custom bookmark folder (supports empty folders displayed immediately
    /// on the Bookmarks Bar). Returns the cleaned folder path, or `nil` if empty/invalid.
    @discardableResult
    public func addFolder(path: [String]) throws -> [String]? {
        let cleaned = Self.cleanFolderPath(path)
        guard !cleaned.isEmpty else {
            return nil
        }

        let snapshotToPersist: BookmarkHistorySnapshot? = stateLock.withLock { state in
            if state.customFolders.contains(cleaned) {
                return nil
            }
            state.customFolders.append(cleaned)
            state.updatedAt = Date()
            state.bookmarksVersion &+= 1
            return Self.makeSnapshot(from: state)
        }

        if let snapshotToPersist {
            try persistSynchronously(snapshotToPersist)
        }
        return cleaned
    }

    /// Renames a bookmark folder and cascades the updated path prefix to all nested bookmarks
    /// and custom subfolders, then atomically persists `0600`.
    @discardableResult
    public func renameFolder(path oldPath: [String], newName: String) throws -> [String]? {
        let cleanedOldPath = Self.cleanFolderPath(oldPath)
        let cleanedNewName = Self.cleanSingleLine(newName)
        guard !cleanedOldPath.isEmpty, !cleanedNewName.isEmpty else {
            return nil
        }

        let newPath = Array(cleanedOldPath.dropLast()) + [cleanedNewName]
        if newPath == cleanedOldPath {
            return newPath
        }

        let (didChange, snapshotToPersist): (Bool, BookmarkHistorySnapshot?) = stateLock.withLock { state in
            var changed = false

            for key in state.bookmarkOrder {
                guard let bookmark = state.bookmarksByKey[key] else { continue }
                let bmPath = Self.cleanFolderPath(bookmark.folderPath)
                if Self.path(bmPath, hasPrefix: cleanedOldPath) {
                    let suffix = Array(bmPath.dropFirst(cleanedOldPath.count))
                    state.bookmarksByKey[key] = ImportedBookmark(
                        url: bookmark.url,
                        title: bookmark.title,
                        folderPath: newPath + suffix,
                        sourceBrowser: bookmark.sourceBrowser,
                        dateAdded: bookmark.dateAdded,
                        faviconURL: bookmark.faviconURL,
                        isIconOnly: bookmark.isIconOnly
                    )
                    changed = true
                }
            }

            var updatedFolders: [[String]] = []
            updatedFolders.reserveCapacity(state.customFolders.count)
            for folder in state.customFolders {
                let target: [String]
                if Self.path(folder, hasPrefix: cleanedOldPath) {
                    let suffix = Array(folder.dropFirst(cleanedOldPath.count))
                    target = newPath + suffix
                    changed = true
                } else {
                    target = folder
                }
                if !updatedFolders.contains(target) {
                    updatedFolders.append(target)
                }
            }
            state.customFolders = updatedFolders

            guard changed else {
                return (false, nil)
            }
            state.updatedAt = Date()
            state.bookmarksVersion &+= 1
            return (true, Self.makeSnapshot(from: state))
        }

        if let snapshotToPersist {
            try persistSynchronously(snapshotToPersist)
        }
        return didChange ? newPath : nil
    }

    /// Deletes a bookmark folder along with all nested bookmarks and custom subfolders under `path`,
    /// persisting atomically (`0600`). Returns the number of bookmarks removed.
    @discardableResult
    public func deleteFolder(path targetPath: [String]) throws -> Int {
        let cleanedTarget = Self.cleanFolderPath(targetPath)
        guard !cleanedTarget.isEmpty else {
            return 0
        }

        let (removedBookmarksCount, snapshotToPersist): (Int, BookmarkHistorySnapshot?) = stateLock.withLock { state in
            var removedCount = 0
            var remainingOrder: [String] = []
            remainingOrder.reserveCapacity(state.bookmarkOrder.count)

            for key in state.bookmarkOrder {
                guard let bookmark = state.bookmarksByKey[key] else { continue }
                let bmPath = Self.cleanFolderPath(bookmark.folderPath)
                if Self.path(bmPath, hasPrefix: cleanedTarget) {
                    state.bookmarksByKey.removeValue(forKey: key)
                    removedCount += 1
                } else {
                    remainingOrder.append(key)
                }
            }
            state.bookmarkOrder = remainingOrder

            let previousFolderCount = state.customFolders.count
            state.customFolders.removeAll { folder in
                Self.path(folder, hasPrefix: cleanedTarget)
            }
            let removedAnyCustomFolder = state.customFolders.count != previousFolderCount

            guard removedCount > 0 || removedAnyCustomFolder else {
                return (0, nil)
            }

            state.updatedAt = Date()
            state.bookmarksVersion &+= 1
            return (removedCount, Self.makeSnapshot(from: state))
        }

        if let snapshotToPersist {
            try persistSynchronously(snapshotToPersist)
        }
        return removedBookmarksCount
    }

    /// Moves a single bookmark (`url`) to `destinationFolderPath` and repositions it in `bookmarkOrder`
    /// immediately before `beforeBookmarkURL` or `beforeFolderPath` (or at the end of `destinationFolderPath`
    /// when both targets are `nil`). Persists atomically (`0600`).
    @discardableResult
    public func moveBookmark(
        url: String,
        toFolderPath destinationFolderPath: [String],
        beforeBookmarkURL: String? = nil,
        beforeFolderPath: [String]? = nil
    ) throws -> Bool {
        guard let safeURL = MigrationURLSanitizer.sanitize(url) else {
            return false
        }
        let sourceKey = MigrationURLSanitizer.normalizedKey(for: safeURL)
        let cleanedDest = Self.cleanFolderPath(destinationFolderPath)
        let beforeKey = beforeBookmarkURL.flatMap { MigrationURLSanitizer.sanitize($0) }
            .map { MigrationURLSanitizer.normalizedKey(for: $0) }
        let cleanedBeforeFolder = beforeFolderPath.map { Self.cleanFolderPath($0) }

        if let beforeKey, beforeKey == sourceKey {
            return false
        }

        let (moved, snapshotToPersist): (Bool, BookmarkHistorySnapshot?) = stateLock.withLock { state in
            guard let existing = state.bookmarksByKey[sourceKey] else {
                return (false, nil)
            }

            let updated = ImportedBookmark(
                url: existing.url,
                title: existing.title,
                folderPath: cleanedDest,
                sourceBrowser: existing.sourceBrowser,
                dateAdded: existing.dateAdded,
                faviconURL: existing.faviconURL,
                isIconOnly: existing.isIconOnly
            )
            state.bookmarksByKey[sourceKey] = updated
            state.bookmarkOrder.removeAll { $0 == sourceKey }

            let insertIndex: Int
            if let beforeKey, let idx = state.bookmarkOrder.firstIndex(of: beforeKey) {
                insertIndex = idx
            } else if let targetFolder = cleanedBeforeFolder, !targetFolder.isEmpty,
                      let idx = state.bookmarkOrder.firstIndex(where: { key in
                          guard let bm = state.bookmarksByKey[key] else { return false }
                          return Self.path(Self.cleanFolderPath(bm.folderPath), hasPrefix: targetFolder)
                      }) {
                insertIndex = idx
            } else if !cleanedDest.isEmpty,
                      let lastIdx = state.bookmarkOrder.lastIndex(where: { key in
                          guard let bm = state.bookmarksByKey[key] else { return false }
                          return Self.path(Self.cleanFolderPath(bm.folderPath), hasPrefix: cleanedDest)
                      }) {
                insertIndex = lastIdx + 1
            } else {
                insertIndex = state.bookmarkOrder.count
            }

            state.bookmarkOrder.insert(sourceKey, at: min(insertIndex, state.bookmarkOrder.count))
            state.updatedAt = Date()
            state.bookmarksVersion &+= 1
            return (true, Self.makeSnapshot(from: state))
        }

        if moved, let snapshotToPersist {
            try persistSynchronously(snapshotToPersist)
        }
        return moved
    }

    /// Moves a folder (and all its descendant bookmarks and custom subfolders) to `destinationParentPath`
    /// and repositions its bookmarks as a contiguous block immediately before `beforeBookmarkURL` or
    /// `beforeFolderPath` (or at the end of `destinationParentPath`). Rejects moving a folder into itself
    /// or one of its descendants. Persists atomically (`0600`).
    @discardableResult
    public func moveFolder(
        path sourceFolderPath: [String],
        toParentPath destinationParentPath: [String],
        beforeBookmarkURL: String? = nil,
        beforeFolderPath: [String]? = nil
    ) throws -> Bool {
        let cleanedSource = Self.cleanFolderPath(sourceFolderPath)
        guard let folderName = cleanedSource.last, !folderName.isEmpty else {
            return false
        }
        let cleanedParent = Self.cleanFolderPath(destinationParentPath)
        let newFolderPath = cleanedParent + [folderName]

        // Prevent moving a folder into itself or a descendant.
        if Self.path(cleanedParent, hasPrefix: cleanedSource) {
            return false
        }
        if let beforeFolder = beforeFolderPath.map({ Self.cleanFolderPath($0) }),
           Self.path(beforeFolder, hasPrefix: cleanedSource) {
            return false
        }

        let beforeKey = beforeBookmarkURL.flatMap { MigrationURLSanitizer.sanitize($0) }
            .map { MigrationURLSanitizer.normalizedKey(for: $0) }
        let cleanedBeforeFolder = beforeFolderPath.map { Self.cleanFolderPath($0) }

        let (moved, snapshotToPersist): (Bool, BookmarkHistorySnapshot?) = stateLock.withLock { state in
            var movedKeys: [String] = []
            var remainingOrder: [String] = []
            remainingOrder.reserveCapacity(state.bookmarkOrder.count)

            for key in state.bookmarkOrder {
                guard let bm = state.bookmarksByKey[key] else { continue }
                let bmPath = Self.cleanFolderPath(bm.folderPath)
                if Self.path(bmPath, hasPrefix: cleanedSource) {
                    let suffix = Array(bmPath.dropFirst(cleanedSource.count))
                    let updatedPath = newFolderPath + suffix
                    state.bookmarksByKey[key] = ImportedBookmark(
                        url: bm.url,
                        title: bm.title,
                        folderPath: updatedPath,
                        sourceBrowser: bm.sourceBrowser,
                        dateAdded: bm.dateAdded,
                        faviconURL: bm.faviconURL,
                        isIconOnly: bm.isIconOnly
                    )
                    movedKeys.append(key)
                } else {
                    remainingOrder.append(key)
                }
            }

            var updatedCustomFolders: [[String]] = []
            var movedCustomFolders: [[String]] = []
            var foundMatchingCustom = false
            for folder in state.customFolders {
                if Self.path(folder, hasPrefix: cleanedSource) {
                    let suffix = Array(folder.dropFirst(cleanedSource.count))
                    movedCustomFolders.append(newFolderPath + suffix)
                    foundMatchingCustom = true
                } else {
                    updatedCustomFolders.append(folder)
                }
            }

            guard !movedKeys.isEmpty || foundMatchingCustom else {
                return (false, nil)
            }

            if !movedKeys.isEmpty {
                let insertIndex: Int
                if let beforeKey, let idx = remainingOrder.firstIndex(of: beforeKey) {
                    insertIndex = idx
                } else if let targetFolder = cleanedBeforeFolder, !targetFolder.isEmpty,
                          let idx = remainingOrder.firstIndex(where: { key in
                              guard let bm = state.bookmarksByKey[key] else { return false }
                              return Self.path(Self.cleanFolderPath(bm.folderPath), hasPrefix: targetFolder)
                          }) {
                    insertIndex = idx
                } else if !cleanedParent.isEmpty,
                          let lastIdx = remainingOrder.lastIndex(where: { key in
                              guard let bm = state.bookmarksByKey[key] else { return false }
                              return Self.path(Self.cleanFolderPath(bm.folderPath), hasPrefix: cleanedParent)
                          }) {
                    insertIndex = lastIdx + 1
                } else {
                    insertIndex = remainingOrder.count
                }
                remainingOrder.insert(contentsOf: movedKeys, at: min(insertIndex, remainingOrder.count))
                state.bookmarkOrder = remainingOrder
            }

            if !movedCustomFolders.isEmpty {
                if let targetFolder = cleanedBeforeFolder,
                   let idx = updatedCustomFolders.firstIndex(where: { Self.path($0, hasPrefix: targetFolder) }) {
                    updatedCustomFolders.insert(contentsOf: movedCustomFolders, at: idx)
                } else {
                    updatedCustomFolders.append(contentsOf: movedCustomFolders)
                }
                state.customFolders = updatedCustomFolders
            }

            state.updatedAt = Date()
            state.bookmarksVersion &+= 1
            return (true, Self.makeSnapshot(from: state))
        }

        if moved, let snapshotToPersist {
            try persistSynchronously(snapshotToPersist)
        }
        return moved
    }

    /// Removes a single persisted history entry matching the normalized `url` key and atomically persists `0600`.
    /// Returns `true` if a matching history entry existed and was removed.
    @discardableResult
    public func removeHistoryEntry(url: String) throws -> Bool {
        guard let safeURL = MigrationURLSanitizer.sanitize(url) else {
            return false
        }
        let key = MigrationURLSanitizer.normalizedKey(for: safeURL)

        let snapshotToPersist: BookmarkHistorySnapshot? = stateLock.withLock { state in
            guard state.historyByKey.removeValue(forKey: key) != nil else {
                return nil
            }
            state.historyOrder.removeAll { $0 == key }
            state.updatedAt = Date()
            state.historyVersion &+= 1
            return Self.makeSnapshot(from: state)
        }

        guard let snapshotToPersist else {
            return false
        }

        try persistSynchronously(snapshotToPersist)
        return true
    }

    /// Clears persisted browsing history entries and atomically persists `0600`.
    /// - Parameter cutoffDate: If `nil`, removes all history entries. Otherwise removes entries with
    ///   `lastVisitedAt == nil || lastVisitedAt >= cutoffDate`.
    /// - Returns: The number of history entries removed.
    @discardableResult
    public func clearHistory(since cutoffDate: Date? = nil) throws -> Int {
        let (removedCount, snapshotToPersist): (Int, BookmarkHistorySnapshot?) = stateLock.withLock { state in
            guard !state.historyOrder.isEmpty || !state.historyByKey.isEmpty else {
                return (0, nil)
            }

            var removed = 0
            if let cutoffDate {
                var remainingOrder: [String] = []
                remainingOrder.reserveCapacity(state.historyOrder.count)

                for key in state.historyOrder {
                    guard let entry = state.historyByKey[key] else { continue }
                    let shouldRemove: Bool
                    if let visitedAt = entry.lastVisitedAt {
                        shouldRemove = visitedAt >= cutoffDate
                    } else {
                        shouldRemove = true
                    }
                    if shouldRemove {
                        state.historyByKey.removeValue(forKey: key)
                        removed += 1
                    } else {
                        remainingOrder.append(key)
                    }
                }
                state.historyOrder = remainingOrder
            } else {
                removed = state.historyByKey.count
                state.historyByKey.removeAll(keepingCapacity: false)
                state.historyOrder.removeAll(keepingCapacity: false)
            }

            guard removed > 0 else {
                return (0, nil)
            }

            state.updatedAt = Date()
            state.historyVersion &+= 1
            return (removed, Self.makeSnapshot(from: state))
        }

        if let snapshotToPersist {
            try persistSynchronously(snapshotToPersist)
        }
        return removedCount
    }

    /// Records a single browsing visit for a valid `http`/`https` URL and atomically persists `0600`.
    ///
    /// - Non-`http`/`https` or malformed URLs are strictly ignored via `MigrationURLSanitizer`.
    /// - Existing entries increment `visitCount`, retain the newer `lastVisitedAt`, update `title`
    ///   when non-empty, and move to the front of `historyOrder`.
    public func recordVisit(url: String, title: String, visitedAt: Date = Date()) throws {
        guard let safeURL = MigrationURLSanitizer.sanitize(url) else {
            return
        }
        let key = MigrationURLSanitizer.normalizedKey(for: safeURL)
        let cleanedExplicitTitle = title
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let snapshotToPersist: BookmarkHistorySnapshot = stateLock.withLock { state in
            if let existing = state.historyByKey[key] {
                let (nextVisits, overflow) = existing.visitCount.addingReportingOverflow(1)
                let updatedVisits = overflow ? Int.max : nextVisits
                let updatedVisitedAt = Self.latestDate(existing.lastVisitedAt, visitedAt)
                let updatedTitle = cleanedExplicitTitle.isEmpty ? existing.title : cleanedExplicitTitle

                state.historyByKey[key] = ImportedHistoryEntry(
                    url: existing.url,
                    title: updatedTitle,
                    visitCount: updatedVisits,
                    lastVisitedAt: updatedVisitedAt,
                    sourceBrowser: existing.sourceBrowser
                )
                state.historyOrder.removeAll { $0 == key }
                state.historyOrder.insert(key, at: 0)
            } else {
                let resolvedTitle = cleanedExplicitTitle.isEmpty
                    ? MigrationURLSanitizer.cleanTitle(nil, fallbackURL: safeURL)
                    : cleanedExplicitTitle
                state.historyByKey[key] = ImportedHistoryEntry(
                    url: safeURL,
                    title: resolvedTitle,
                    visitCount: 1,
                    lastVisitedAt: visitedAt,
                    sourceBrowser: .chrome
                )
                state.historyOrder.insert(key, at: 0)
            }

            state.updatedAt = Date()
            state.historyVersion &+= 1
            return Self.makeSnapshot(from: state)
        }

        try persistSynchronously(snapshotToPersist)
    }

    /// Non-blocking variant of `recordVisit` for main-thread navigation hot paths:
    /// updates in-memory history immediately and coalesces full JSON serialization + `fsync`
    /// onto a background utility queue so 20+ MB history stores never stutter the UI thread.
    public func recordVisitAsync(url: String, title: String, visitedAt: Date = Date()) {
        guard let safeURL = MigrationURLSanitizer.sanitize(url) else {
            return
        }
        let key = MigrationURLSanitizer.normalizedKey(for: safeURL)
        let cleanedExplicitTitle = title
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        stateLock.withLock { state in
            if let existing = state.historyByKey[key] {
                let (nextVisits, overflow) = existing.visitCount.addingReportingOverflow(1)
                let updatedVisits = overflow ? Int.max : nextVisits
                let updatedVisitedAt = Self.latestDate(existing.lastVisitedAt, visitedAt)
                let updatedTitle = cleanedExplicitTitle.isEmpty ? existing.title : cleanedExplicitTitle

                state.historyByKey[key] = ImportedHistoryEntry(
                    url: existing.url,
                    title: updatedTitle,
                    visitCount: updatedVisits,
                    lastVisitedAt: updatedVisitedAt,
                    sourceBrowser: existing.sourceBrowser
                )
                if state.historyOrder.first != key {
                    state.historyOrder.removeAll { $0 == key }
                    state.historyOrder.insert(key, at: 0)
                }
            } else {
                let resolvedTitle = cleanedExplicitTitle.isEmpty
                    ? MigrationURLSanitizer.cleanTitle(nil, fallbackURL: safeURL)
                    : cleanedExplicitTitle
                state.historyByKey[key] = ImportedHistoryEntry(
                    url: safeURL,
                    title: resolvedTitle,
                    visitCount: 1,
                    lastVisitedAt: visitedAt,
                    sourceBrowser: .chrome
                )
                state.historyOrder.insert(key, at: 0)
            }
            state.updatedAt = Date()
            state.historyVersion &+= 1
        }

        scheduleCoalescedBackgroundPersist(delaySeconds: 1.5)
    }

    /// Reloads persisted state from `<dataDir>/bookmarks-history.json`, re-sanitizing all URLs.
    public func reloadFromDisk() throws {
        flushPendingPersistence()
        guard let storageURL else { return }
        guard FileManager.default.fileExists(atPath: storageURL.path) else {
            stateLock.withLock { $0 = StoreState() }
            return
        }

        let data = try Self.readFileNoFollow(at: storageURL)
        guard !data.isEmpty else {
            stateLock.withLock { $0 = StoreState() }
            return
        }

        let decoder = Self.makeJSONDecoder()
        let decoded: BookmarkHistorySnapshot
        do {
            decoded = try decoder.decode(BookmarkHistorySnapshot.self, from: data)
        } catch {
            throw BrowserMigrationError.storageFailure(
                path: storageURL.path,
                detail: "讀取 bookmarks-history.json 失敗：\(error.localizedDescription)"
            )
        }

        var nextState = StoreState()
        nextState.updatedAt = decoded.updatedAt
        nextState.bookmarkOrder.reserveCapacity(decoded.bookmarks.count)
        nextState.bookmarksByKey.reserveCapacity(decoded.bookmarks.count)
        nextState.historyOrder.reserveCapacity(decoded.history.count)
        nextState.historyByKey.reserveCapacity(decoded.history.count)

        for bookmark in decoded.bookmarks {
            guard let safeURL = MigrationURLSanitizer.sanitize(bookmark.url) else { continue }
            let key = MigrationURLSanitizer.normalizedKey(for: safeURL)
            guard nextState.bookmarksByKey[key] == nil else { continue }
            nextState.bookmarksByKey[key] = ImportedBookmark(
                url: safeURL,
                title: MigrationURLSanitizer.cleanTitle(bookmark.title, fallbackURL: safeURL),
                folderPath: bookmark.folderPath,
                sourceBrowser: bookmark.sourceBrowser,
                dateAdded: bookmark.dateAdded,
                faviconURL: bookmark.faviconURL.flatMap { MigrationURLSanitizer.sanitize($0) },
                isIconOnly: bookmark.isIconOnly
            )
            nextState.bookmarkOrder.append(key)
        }

        for entry in decoded.history {
            guard let safeURL = MigrationURLSanitizer.sanitize(entry.url) else { continue }
            let key = MigrationURLSanitizer.normalizedKey(for: safeURL)
            let normalizedVisits = max(1, entry.visitCount)
            if let existing = nextState.historyByKey[key] {
                let (sumVisits, overflow) = existing.visitCount.addingReportingOverflow(normalizedVisits)
                nextState.historyByKey[key] = ImportedHistoryEntry(
                    url: existing.url,
                    title: existing.title,
                    visitCount: overflow ? Int.max : sumVisits,
                    lastVisitedAt: Self.latestDate(existing.lastVisitedAt, entry.lastVisitedAt),
                    sourceBrowser: existing.sourceBrowser
                )
            } else {
                nextState.historyByKey[key] = ImportedHistoryEntry(
                    url: safeURL,
                    title: MigrationURLSanitizer.cleanTitle(entry.title, fallbackURL: safeURL),
                    visitCount: normalizedVisits,
                    lastVisitedAt: entry.lastVisitedAt,
                    sourceBrowser: entry.sourceBrowser
                )
                nextState.historyOrder.append(key)
            }
        }

        var seenFolders = Set<[String]>()
        for rawFolder in decoded.customFolders {
            let cleaned = Self.cleanFolderPath(rawFolder)
            guard !cleaned.isEmpty, seenFolders.insert(cleaned).inserted else { continue }
            nextState.customFolders.append(cleaned)
        }

        let finalState = nextState
        stateLock.withLock { state in
            var updated = finalState
            updated.bookmarksVersion = state.bookmarksVersion &+ 1
            updated.historyVersion = state.historyVersion &+ 1
            state = updated
        }
    }

    /// Clears all in-memory entries and removes the persisted JSON file if present.
    public func removeAll() throws {
        persistStateLock.withLock { state in
            state.workItem?.cancel()
            state.workItem = nil
            state.isDirty = false
        }
        stateLock.withLock { state in
            let nextBookmarksVersion = state.bookmarksVersion &+ 1
            let nextHistoryVersion = state.historyVersion &+ 1
            state = StoreState()
            state.bookmarksVersion = nextBookmarksVersion
            state.historyVersion = nextHistoryVersion
        }
        if let storageURL, FileManager.default.fileExists(atPath: storageURL.path) {
            do {
                try FileManager.default.removeItem(at: storageURL)
            } catch {
                throw BrowserMigrationError.storageFailure(
                    path: storageURL.path,
                    detail: error.localizedDescription
                )
            }
        }
    }

    // MARK: - Private Helpers

    /// Upgrades an already-persisted bookmark in place on re-import so previously degraded titles
    /// (e.g. raw host fallback like `www.pinterest.com`), empty/outdated `folderPath`, missing `faviconURL`,
    /// or `isIconOnly` metadata are cleanly repaired without creating duplicate rows or altering dedup counts.
    private static func upgradeExistingBookmark(
        existing: ImportedBookmark,
        incoming: ImportedBookmark
    ) -> ImportedBookmark? {
        let existingTitleIsFallback = MigrationURLSanitizer.isFallbackHostOrURLTitle(
            existing.title,
            for: existing.url
        )
        let incomingTitleIsFallback = MigrationURLSanitizer.isFallbackHostOrURLTitle(
            incoming.title,
            for: incoming.url
        )

        let nextTitle: String
        let nextFolderPath: [String]
        let nextFaviconURL: String?
        let nextIsIconOnly: Bool
        let nextDateAdded: Date?

        if existing.sourceBrowser == incoming.sourceBrowser {
            // Re-importing from the same browser: prefer the fresh source title unless it regresses
            // a real title down to a bare host fallback, and always adopt non-empty updated folders/favicons.
            if !incomingTitleIsFallback || existingTitleIsFallback {
                nextTitle = incoming.title
            } else {
                nextTitle = existing.title
            }
            nextFolderPath = incoming.folderPath.isEmpty ? existing.folderPath : incoming.folderPath
            nextFaviconURL = incoming.faviconURL ?? existing.faviconURL
            nextIsIconOnly = incoming.isIconOnly
            nextDateAdded = incoming.dateAdded ?? existing.dateAdded
        } else {
            // Cross-browser duplicate: never overwrite another browser's good title or folder hierarchy,
            // only repair degraded host-only titles, missing folders, or missing favicon URLs.
            nextTitle = (existingTitleIsFallback && !incomingTitleIsFallback) ? incoming.title : existing.title
            nextFolderPath = (existing.folderPath.isEmpty && !incoming.folderPath.isEmpty)
                ? incoming.folderPath
                : existing.folderPath
            nextFaviconURL = existing.faviconURL ?? incoming.faviconURL
            nextIsIconOnly = existing.isIconOnly
            nextDateAdded = existing.dateAdded ?? incoming.dateAdded
        }

        let upgraded = ImportedBookmark(
            url: existing.url,
            title: nextTitle,
            folderPath: nextFolderPath,
            sourceBrowser: existing.sourceBrowser,
            dateAdded: nextDateAdded,
            faviconURL: nextFaviconURL,
            isIconOnly: nextIsIconOnly
        )
        return (upgraded == existing) ? nil : upgraded
    }

    private static func makeSnapshot(from state: StoreState) -> BookmarkHistorySnapshot {
        BookmarkHistorySnapshot(
            schemaVersion: BookmarkHistorySnapshot.currentSchemaVersion,
            updatedAt: state.updatedAt,
            bookmarks: state.bookmarkOrder.compactMap { state.bookmarksByKey[$0] },
            history: state.historyOrder.compactMap { state.historyByKey[$0] },
            customFolders: state.customFolders
        )
    }

    private static func cleanSingleLine(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanFolderPath(_ path: [String]) -> [String] {
        path.map { cleanSingleLine($0) }.filter { !$0.isEmpty }
    }

    private static func path(_ candidate: [String], hasPrefix prefix: [String]) -> Bool {
        guard !prefix.isEmpty, candidate.count >= prefix.count else { return false }
        for index in prefix.indices where candidate[index] != prefix[index] {
            return false
        }
        return true
    }

    private static func latestDate(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case (nil, nil):
            return nil
        case (let l?, nil):
            return l
        case (nil, let r?):
            return r
        case (let l?, let r?):
            return max(l, r)
        }
    }

    private static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(style.format(date))
        }
        return encoder
    }

    private static func makeJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        let fractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let standardStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            if let parsed = try? fractionalStyle.parse(raw) {
                return parsed
            }
            if let parsed = try? standardStyle.parse(raw) {
                return parsed
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 date string: \(raw)"
            )
        }
        return decoder
    }

    private static func readFileNoFollow(at url: URL) throws -> Data {
        let fd = url.path.withCString { cPath in
            Darwin.open(cPath, O_RDONLY | O_NOFOLLOW)
        }
        guard fd >= 0 else {
            throw BrowserMigrationError.storageFailure(
                path: url.path,
                detail: "無法安全開啟檔案（errno=\(errno)）"
            )
        }
        defer { Darwin.close(fd) }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { ptr in
                Darwin.read(fd, ptr.baseAddress, ptr.count)
            }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw BrowserMigrationError.storageFailure(
                    path: url.path,
                    detail: "讀取檔案失敗（errno=\(errno)）"
                )
            }
            if bytesRead == 0 {
                break
            }
            data.append(buffer, count: bytesRead)
        }
        return data
    }

    /// Atomically writes `snapshot` to `destinationURL` with strict POSIX `0600` permissions:
    /// `O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW` + `fchmod(0o600)` + `fsync` + `rename`.
    private static func persistSnapshotToDisk(
        _ snapshot: BookmarkHistorySnapshot,
        destinationURL: URL
    ) throws {
        let parentDir = destinationURL.deletingLastPathComponent()
        let fm = FileManager.default
        if !fm.fileExists(atPath: parentDir.path) {
            do {
                try fm.createDirectory(
                    at: parentDir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
                )
            } catch {
                throw BrowserMigrationError.storageFailure(
                    path: parentDir.path,
                    detail: "無法建立儲存目錄：\(error.localizedDescription)"
                )
            }
        }

        let payload: Data
        do {
            payload = try makeJSONEncoder().encode(snapshot)
        } catch {
            throw BrowserMigrationError.storageFailure(
                path: destinationURL.path,
                detail: "JSON 編碼失敗：\(error.localizedDescription)"
            )
        }

        let tempURL = parentDir.appendingPathComponent(".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString)")
        try writeAtomicallyWith0600(data: payload, tempURL: tempURL, destinationURL: destinationURL)
    }

    private static func writeAtomicallyWith0600(
        data: Data,
        tempURL: URL,
        destinationURL: URL
    ) throws {
        let tempPath = tempURL.path
        let destPath = destinationURL.path

        let fd = tempPath.withCString { cPath in
            Darwin.open(cPath, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, mode_t(0o600))
        }
        guard fd >= 0 else {
            throw BrowserMigrationError.storageFailure(
                path: tempPath,
                detail: "open 暫存檔失敗（errno=\(errno)）"
            )
        }

        var cleanupTemp = true
        defer {
            Darwin.close(fd)
            if cleanupTemp {
                tempPath.withCString { _ = Darwin.unlink($0) }
            }
        }

        // Enforce exact 0600 permissions regardless of process umask before writing bytes.
        if Darwin.fchmod(fd, mode_t(0o600)) != 0 {
            throw BrowserMigrationError.storageFailure(
                path: tempPath,
                detail: "fchmod(0600) 失敗（errno=\(errno)）"
            )
        }

        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let remaining = rawBuffer.count - totalWritten
                let written = Darwin.write(fd, baseAddress.advanced(by: totalWritten), remaining)
                if written < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw BrowserMigrationError.storageFailure(
                        path: tempPath,
                        detail: "write 失敗（errno=\(errno)）"
                    )
                }
                totalWritten += written
            }
        }

        if Darwin.fsync(fd) != 0 {
            throw BrowserMigrationError.storageFailure(
                path: tempPath,
                detail: "fsync 失敗（errno=\(errno)）"
            )
        }

        let renameResult = tempPath.withCString { srcPtr in
            destPath.withCString { dstPtr in
                Darwin.rename(srcPtr, dstPtr)
            }
        }
        guard renameResult == 0 else {
            throw BrowserMigrationError.storageFailure(
                path: destPath,
                detail: "rename 原子替換失敗（errno=\(errno)）"
            )
        }
        cleanupTemp = false

        _ = destPath.withCString { Darwin.chmod($0, mode_t(0o600)) }
    }
}
