import Foundation

/// High-level coordinator orchestrating 30-second one-click bookmark and history migration
/// from Brave, Google Chrome, Arc, and Safari into Project Prism's `0600` atomic store.
///
/// Concurrency & UI ergonomics:
/// - `Sendable` and safe to hold directly inside `@MainActor` `SettingsViewModel`.
/// - Runs filesystem parsing and read-only SQLite subprocess queries off the main actor so Settings UI
///   remains 120Hz-responsive while migrating thousands of bookmarks and history records.
public final class BrowserMigrationCoordinator: Sendable {
    public let store: BookmarkHistoryStore
    public let discovery: BrowserProfileDiscovery
    public let faviconCacheDirectory: URL?

    /// Creates a coordinator backed by explicit `BookmarkHistoryStore` and `BrowserProfileDiscovery`.
    public init(
        store: BookmarkHistoryStore,
        discovery: BrowserProfileDiscovery = BrowserProfileDiscovery(),
        faviconCacheDirectory: URL? = nil
    ) {
        self.store = store
        self.discovery = discovery
        self.faviconCacheDirectory = faviconCacheDirectory
    }

    /// Creates a coordinator storing `<dataDirectory>/bookmarks-history.json` and scanning `homeDirectory`.
    public convenience init(
        dataDirectory: URL = BookmarkHistoryStore.defaultDataDirectory(),
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        faviconCacheDirectory: URL? = nil
    ) {
        self.init(
            store: BookmarkHistoryStore(dataDirectory: dataDirectory),
            discovery: BrowserProfileDiscovery(homeDirectory: homeDirectory),
            faviconCacheDirectory: faviconCacheDirectory
        )
    }

    /// Convenience initializer accepting a string data directory path (e.g. `PrismCoreService.dataDirectoryPath`,
    /// supporting `":memory:"` or `nil`).
    public convenience init(
        dataDirectoryPath: String?,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        faviconCacheDirectory: URL? = nil
    ) {
        self.init(
            store: BookmarkHistoryStore(dataDirectoryPath: dataDirectoryPath),
            discovery: BrowserProfileDiscovery(homeDirectory: homeDirectory),
            faviconCacheDirectory: faviconCacheDirectory
        )
    }

    /// Discovers all installed Brave, Chrome, Arc, and Safari profiles without touching passwords or cookies.
    public func discoverProfiles() -> [DetectedBrowserProfile] {
        discovery.discoverProfiles()
    }

    /// Loads the latest persisted snapshot of imported bookmarks and history entries.
    public func loadStoreSnapshot() -> BookmarkHistorySnapshot {
        store.snapshot()
    }

    /// Reloads persisted bookmarks and history from disk and returns the refreshed snapshot.
    public func reloadStoreSnapshotFromDisk() throws -> BookmarkHistorySnapshot {
        try store.reloadFromDisk()
        return store.snapshot()
    }

    /// Migrates a single detected browser profile off the main thread, deduplicating and persisting atomically.
    public func migrate(profile: DetectedBrowserProfile) async throws -> MigrationReport {
        let storeRef = self.store
        let targetFaviconsDir = self.faviconCacheDirectory ?? self.store.faviconsDirectoryURL
        return try await Task.detached(priority: .userInitiated) {
            try Self.migrateSync(
                profile: profile,
                into: storeRef,
                faviconsDirectory: targetFaviconsDir
            )
        }.value
    }

    /// Discovers all available local browser profiles and migrates each of them,
    /// isolating per-profile failures (such as Safari Full Disk Access denial) into individual `Result` items.
    public func migrateAllAvailable() async -> [Result<MigrationReport, BrowserMigrationError>] {
        let profiles = discoverProfiles()
        var results: [Result<MigrationReport, BrowserMigrationError>] = []
        results.reserveCapacity(profiles.count)

        for profile in profiles {
            do {
                let report = try await migrate(profile: profile)
                results.append(.success(report))
            } catch let migrationError as BrowserMigrationError {
                results.append(.failure(migrationError))
            } catch {
                results.append(
                    .failure(
                        .storageFailure(
                            path: store.storageURL?.path ?? ":memory:",
                            detail: error.localizedDescription
                        )
                    )
                )
            }
        }

        return results
    }

    // MARK: - Internal Synchronous Pipeline

    private static func migrateSync(
        profile: DetectedBrowserProfile,
        into store: BookmarkHistoryStore,
        faviconsDirectory: URL?
    ) throws -> MigrationReport {
        let startNanos = DispatchTime.now().uptimeNanoseconds

        guard profile.hasAnySource else {
            if profile.requiresFullDiskAccess {
                throw BrowserMigrationError.fullDiskAccessRequired(
                    browser: profile.browser,
                    path: profile.profileName,
                    guidance: BrowserMigrationError.fullDiskAccessGuidance(for: profile.browser)
                )
            }
            throw BrowserMigrationError.sourceNotFound(
                browser: profile.browser,
                path: profile.profileName
            )
        }

        let parsed: ParsedBrowserData
        switch profile.browser {
        case .brave, .chrome:
            parsed = try ChromeBookmarkHistoryParser.parse(profile: profile)
        case .arc:
            parsed = try ArcSidebarAndBookmarkParser.parse(profile: profile)
        case .safari:
            parsed = try SafariPlistAndHistoryParser.parse(profile: profile)
        }

        let mergeOutcome = try store.merge(
            bookmarks: parsed.bookmarks,
            history: parsed.history
        )

        // Persist extracted website favicons atomically into the store-scoped disk cache so
        // BookmarksBarView immediately renders real website icons offline without touching passwords/cookies.
        if let faviconsDirectory,
           (!parsed.faviconsByPageKey.isEmpty || !parsed.faviconsByHost.isEmpty)
        {
            FaviconCache.persistMigratedFavicons(
                byPageKey: parsed.faviconsByPageKey,
                byHost: parsed.faviconsByHost,
                into: faviconsDirectory
            )
        }

        let elapsedNanos = DispatchTime.now().uptimeNanoseconds - startNanos
        let elapsedMs = Int(elapsedNanos / 1_000_000)

        return MigrationReport(
            browser: profile.browser,
            profileName: profile.profileName,
            importedBookmarksCount: mergeOutcome.importedBookmarksCount,
            deduplicatedBookmarksCount: mergeOutcome.deduplicatedBookmarksCount,
            importedHistoryCount: mergeOutcome.importedHistoryCount,
            mergedHistoryCount: mergeOutcome.mergedHistoryCount,
            skippedUnsafeUrlsCount: parsed.skippedUnsafeUrlsCount + mergeOutcome.skippedUnsafeUrlsCount,
            elapsedMilliseconds: elapsedMs,
            warnings: parsed.warnings
        )
    }
}
