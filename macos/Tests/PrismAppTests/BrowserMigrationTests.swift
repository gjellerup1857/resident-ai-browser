import AppKit
import Darwin
import Foundation
import PrismAppCore
import PrismSecurity
import Testing

@Suite("30-Second Chrome / Safari / Arc Browser Migration Tests", .serialized)
struct BrowserMigrationTests {

    // MARK: - 1. 30-Second End-to-End Performance, Fidelity, Deduplication, Sanitization & 0600 Persistence

    @Test("One-click migration of 2,000+ bookmarks & history across Chrome, Arc, and Safari completes well under 30s with exact fidelity, deduplication, URL sanitization, and 0600 restart persistence")
    func endToEndThreeBrowser2000PlusMigrationUnder30Seconds() async throws {
        let sandbox = try TestSandbox()
        defer { sandbox.cleanup() }

        // Reference deterministic timestamps:
        // Chrome WebKit epoch: 2026-06-15T12:00:00Z -> Unix 1_781_524_800 -> WebKit µs (1781524800 + 11644473600) * 1_000_000
        let chromeExpectedDate = Date(timeIntervalSince1970: 1_781_524_800)
        let chromeWebKitMicros: Int64 = (1_781_524_800 + 11_644_473_600) * 1_000_000
        let chromeOlderVisitDate = Date(timeIntervalSince1970: 1_780_000_000)
        let chromeOlderVisitMicros: Int64 = (1_780_000_000 + 11_644_473_600) * 1_000_000

        // Arc CoreData epoch: 2026-07-01T00:00:00Z -> CoreData seconds since 2001-01-01
        let arcExpectedDate = Date(timeIntervalSince1970: 1_782_864_000)
        let arcCoreDataSeconds = arcExpectedDate.timeIntervalSinceReferenceDate
        let arcMidVisitDate = Date(timeIntervalSince1970: 1_781_000_000)
        let arcMidVisitMicros: Int64 = (1_781_000_000 + 11_644_473_600) * 1_000_000

        // Safari CoreData epoch: 2026-08-01T08:30:00Z
        let safariExpectedVisitDate = Date(timeIntervalSince1970: 1_785_573_000)
        let safariCoreDataSeconds = safariExpectedVisitDate.timeIntervalSinceReferenceDate
        let safariBookmarkDate = Date(timeIntervalSince1970: 1_785_000_000)

        // Shared URLs intentionally duplicated across all 3 browsers with normalization variations
        // (case, default port :443, trailing slash) to verify exact cross-browser deduplication & visitCount accumulation.
        let sharedBookmarkChrome = "https://Docs.Swift.ORG:443/swift-book/"
        let sharedBookmarkArc = "https://docs.swift.org/swift-book"
        let sharedBookmarkSafari = "https://DOCS.SWIFT.ORG/swift-book/"

        let sharedHistoryChrome = "https://News.YCombinator.COM:443/"
        let sharedHistoryArc = "https://news.ycombinator.com"
        let sharedHistorySafari = "https://news.ycombinator.com/"

        // Dangerous URLs that MUST be 100% rejected across bookmarks and history.
        let dangerousBookmarkURLs = [
            "javascript:alert('xss')",
            "data:text/html,<script>alert(1)</script>",
            "file:///etc/passwd",
            "vbscript:msgbox(1)",
            "chrome://settings/passwords",
            "about:blank",
        ]
        let dangerousHistoryURLs = [
            "javascript:void(0)",
            "data:application/octet-stream;base64,AAAA",
            "file:///Users/victim/.ssh/id_rsa",
            "chrome://extensions",
            "about:config",
        ]

        // 1) Build realistic Google Chrome fixture:
        //    350 unique bookmarks + 1 shared bookmark + 6 unsafe bookmarks
        //    500 unique history + 1 shared history (visit_count = 3, older timestamp) + 5 unsafe history
        try sandbox.createChromeFixture(
            profileName: "Default",
            uniqueBookmarkCount: 350,
            sharedBookmarkURL: sharedBookmarkChrome,
            unsafeBookmarkURLs: dangerousBookmarkURLs,
            bookmarkDateWebKitMicros: chromeWebKitMicros,
            uniqueHistoryCount: 500,
            sharedHistoryURL: sharedHistoryChrome,
            sharedHistoryVisits: 3,
            sharedHistoryWebKitMicros: chromeOlderVisitMicros,
            unsafeHistoryURLs: dangerousHistoryURLs,
            useWALMode: true
        )

        // 2) Build realistic Arc Browser fixture:
        //    200 unique StorableSidebar bookmarks (Spaces / Pinned / Top Apps / nested folders) + 150 Chromium Bookmarks
        //    + 1 shared bookmark + 4 unsafe bookmarks
        //    500 unique history + 1 shared history (visit_count = 5, mid timestamp) + 3 unsafe history
        try sandbox.createArcFixture(
            profileName: "Default",
            sidebarUniqueBookmarkCount: 200,
            chromiumUniqueBookmarkCount: 150,
            sharedBookmarkURL: sharedBookmarkArc,
            unsafeBookmarkURLs: Array(dangerousBookmarkURLs.prefix(4)),
            arcCoreDataSeconds: arcCoreDataSeconds,
            chromeWebKitMicros: chromeWebKitMicros,
            uniqueHistoryCount: 500,
            sharedHistoryURL: sharedHistoryArc,
            sharedHistoryVisits: 5,
            sharedHistoryWebKitMicros: arcMidVisitMicros,
            unsafeHistoryURLs: Array(dangerousHistoryURLs.prefix(3))
        )

        // 3) Build realistic Safari fixture (Binary Bookmarks.plist + History.db):
        //    300 unique bookmarks + 1 shared bookmark + 4 unsafe bookmarks
        //    450 unique history + 1 shared history (visit_count = 7, newest timestamp) + 3 unsafe history
        try sandbox.createSafariFixture(
            uniqueBookmarkCount: 300,
            sharedBookmarkURL: sharedBookmarkSafari,
            unsafeBookmarkURLs: Array(dangerousBookmarkURLs.suffix(4)),
            bookmarkDate: safariBookmarkDate,
            uniqueHistoryCount: 450,
            sharedHistoryURL: sharedHistorySafari,
            sharedHistoryVisits: 7,
            sharedHistoryCoreDataSeconds: safariCoreDataSeconds,
            unsafeHistoryURLs: Array(dangerousHistoryURLs.suffix(3)),
            plistFormat: .binary
        )

        // Total valid unique records:
        //   Bookmarks: 350 (Chrome) + 350 (Arc) + 300 (Safari) + 1 (shared) = 1,001 unique bookmarks (+ 2 deduped)
        //   History:   500 (Chrome) + 500 (Arc) + 450 (Safari) + 1 (shared) = 1,451 unique history (+ 2 merged, visitCount = 3+5+7 = 15)
        //   Grand total: 2,452 unique records (>= 2,000 PRD requirement!)
        //   Unsafe URLs skipped: Chrome(6+5=11) + Arc(4+3=7) + Safari(4+3=7) = 25

        let coordinator = BrowserMigrationCoordinator(
            dataDirectory: sandbox.dataDir,
            homeDirectory: sandbox.homeDir
        )

        let discovered = coordinator.discoverProfiles()
        #expect(discovered.count == 3)
        #expect(discovered.map(\.browser) == [.chrome, .arc, .safari])
        #expect(discovered.allSatisfy { !$0.requiresFullDiskAccess })

        // Measure end-to-end 30-second one-click migration wall clock.
        let startNanos = DispatchTime.now().uptimeNanoseconds
        let results = await coordinator.migrateAllAvailable()
        let totalElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000_000.0

        #expect(results.count == 3)

        var reports: [MigrationReport] = []
        for result in results {
            switch result {
            case .success(let report):
                reports.append(report)
            case .failure(let err):
                Issue.record("Unexpected migration failure: \(err.localizedDescription)")
            }
        }
        #expect(reports.count == 3)

        let totalImportedBookmarks = reports.reduce(0) { $0 + $1.importedBookmarksCount }
        let totalDedupBookmarks = reports.reduce(0) { $0 + $1.deduplicatedBookmarksCount }
        let totalImportedHistory = reports.reduce(0) { $0 + $1.importedHistoryCount }
        let totalMergedHistory = reports.reduce(0) { $0 + $1.mergedHistoryCount }
        let totalSkippedUnsafe = reports.reduce(0) { $0 + $1.skippedUnsafeUrlsCount }

        print(
            "[BrowserMigrationTests] 3-browser migration (Chrome+Arc+Safari): " +
            "\(totalImportedBookmarks) unique bookmarks (\(totalDedupBookmarks) deduped), " +
            "\(totalImportedHistory) unique history (\(totalMergedHistory) merged), " +
            "\(totalSkippedUnsafe) unsafe URLs blocked in \(String(format: "%.2f", totalElapsedMs)) ms " +
            "(limit: 30000 ms)"
        )

        // Assert strict < 30,000 ms SLA.
        #expect(totalElapsedMs < 30_000.0, "Migration took \(totalElapsedMs)ms, exceeding 30,000ms SLA")

        // Assert exact counts.
        #expect(totalImportedBookmarks == 1_001)
        #expect(totalDedupBookmarks == 2)
        #expect(totalImportedHistory == 1_451)
        #expect(totalMergedHistory == 2)
        #expect(totalImportedBookmarks + totalImportedHistory >= 2_000)
        #expect(totalSkippedUnsafe == 25)

        // Verify in-memory snapshot accuracy.
        let snapshot = coordinator.loadStoreSnapshot()
        #expect(snapshot.bookmarks.count == 1_001)
        #expect(snapshot.history.count == 1_451)

        // 100% of stored URLs must strictly be http/https — zero dangerous schemes allowed.
        for bookmark in snapshot.bookmarks {
            let lower = bookmark.url.lowercased()
            #expect(lower.hasPrefix("http://") || lower.hasPrefix("https://"))
            #expect(!lower.hasPrefix("javascript:"))
            #expect(!lower.hasPrefix("data:"))
            #expect(!lower.hasPrefix("file:"))
            #expect(!lower.hasPrefix("vbscript:"))
            #expect(!lower.hasPrefix("chrome://"))
            #expect(!lower.hasPrefix("about:"))
        }
        for entry in snapshot.history {
            let lower = entry.url.lowercased()
            #expect(lower.hasPrefix("http://") || lower.hasPrefix("https://"))
        }

        // Verify exact folder hierarchies and timestamps across all 3 browsers.
        let chromeNested = try #require(
            snapshot.bookmarks.first { $0.url == "https://chrome.example.com/bookmark/0" }
        )
        #expect(chromeNested.sourceBrowser == .chrome)
        #expect(chromeNested.folderPath == ["Bookmarks Bar", "Engineering", "Rust"])
        #expect(chromeNested.dateAdded != nil)
        #expect(abs((chromeNested.dateAdded?.timeIntervalSince1970 ?? 0) - chromeExpectedDate.timeIntervalSince1970) < 0.01)

        let arcTopApp = try #require(
            snapshot.bookmarks.first { $0.url == "https://arc-sidebar.example.com/top-app/0" }
        )
        #expect(arcTopApp.sourceBrowser == .arc)
        #expect(arcTopApp.folderPath == ["Arc", "Top Apps"])
        #expect(abs((arcTopApp.dateAdded?.timeIntervalSince1970 ?? 0) - arcExpectedDate.timeIntervalSince1970) < 0.01)

        let arcPinnedNested = try #require(
            snapshot.bookmarks.first { $0.url == "https://arc-sidebar.example.com/pinned/1" }
        )
        #expect(arcPinnedNested.sourceBrowser == .arc)
        #expect(arcPinnedNested.folderPath == ["Arc", "Work Space", "Pinned", "AI Docs"])

        let safariNested = try #require(
            snapshot.bookmarks.first { $0.url == "https://safari.example.com/bookmark/0" }
        )
        #expect(safariNested.sourceBrowser == .safari)
        #expect(safariNested.folderPath == ["BookmarksBar", "Reading", "macOS"])
        #expect(abs((safariNested.dateAdded?.timeIntervalSince1970 ?? 0) - safariBookmarkDate.timeIntervalSince1970) < 0.01)

        // Verify cross-browser history timestamps & merge: visitCount = 3 + 5 + 7 = 15, lastVisitedAt = newest (Safari).
        let chromeUniqueHistory = try #require(
            snapshot.history.first { $0.url == "https://chrome-history.example.com/page/0" }
        )
        #expect(chromeUniqueHistory.sourceBrowser == .chrome)
        #expect(
            abs((chromeUniqueHistory.lastVisitedAt?.timeIntervalSince1970 ?? 0) - chromeOlderVisitDate.timeIntervalSince1970) < 0.01
        )

        let arcUniqueHistory = try #require(
            snapshot.history.first { $0.url == "https://arc-history.example.com/page/0" }
        )
        #expect(arcUniqueHistory.sourceBrowser == .arc)
        #expect(
            abs((arcUniqueHistory.lastVisitedAt?.timeIntervalSince1970 ?? 0) - arcMidVisitDate.timeIntervalSince1970) < 0.01
        )

        let mergedSharedHistory = try #require(
            snapshot.history.first {
                MigrationURLSanitizer.normalizedKey(for: $0.url) == "https://news.ycombinator.com"
            }
        )
        #expect(mergedSharedHistory.visitCount == 15)
        #expect(
            abs((mergedSharedHistory.lastVisitedAt?.timeIntervalSince1970 ?? 0) - safariExpectedVisitDate.timeIntervalSince1970) < 0.01
        )

        // Verify on-disk file path, exact 0600 POSIX permissions, and zero dangerous scheme strings on disk.
        let persistedURL = sandbox.dataDir.appendingPathComponent("bookmarks-history.json")
        #expect(FileManager.default.fileExists(atPath: persistedURL.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: persistedURL.path)
        let posixMode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
        #expect((posixMode & 0o777) == 0o600, "Expected 0600 permissions, got 0o\(String(posixMode & 0o777, radix: 8))")

        let rawPersistedText = try String(contentsOf: persistedURL, encoding: .utf8)
        #expect(!rawPersistedText.contains("javascript:"))
        #expect(!rawPersistedText.contains("data:text/html"))
        #expect(!rawPersistedText.contains("file:///etc/passwd"))
        #expect(!rawPersistedText.contains("vbscript:"))

        // Verify zero temporary SQLite copy directories leaked after migration completed.
        let tempEntries = (try? FileManager.default.contentsOfDirectory(
            atPath: FileManager.default.temporaryDirectory.path
        )) ?? []
        let leakedSQLiteTempDirs = tempEntries.filter { $0.hasPrefix("prism-migration-sqlite-") }
        #expect(leakedSQLiteTempDirs.isEmpty, "Leaked temporary SQLite directories: \(leakedSQLiteTempDirs)")

        // Verify full restart durability by instantiating a brand-new coordinator pointing at the same dataDir.
        let restartedCoordinator = BrowserMigrationCoordinator(
            dataDirectory: sandbox.dataDir,
            homeDirectory: sandbox.homeDir
        )
        let reloaded = restartedCoordinator.loadStoreSnapshot()
        #expect(reloaded.bookmarks.count == 1_001)
        #expect(reloaded.history.count == 1_451)
        let reloadedShared = try #require(
            reloaded.history.first {
                MigrationURLSanitizer.normalizedKey(for: $0.url) == "https://news.ycombinator.com"
            }
        )
        #expect(reloadedShared.visitCount == 15)
        #expect(
            abs((reloadedShared.lastVisitedAt?.timeIntervalSince1970 ?? 0) - safariExpectedVisitDate.timeIntervalSince1970) < 0.01
        )
    }

    // MARK: - 2. Safari Full Disk Access Denied (`chmod 000`) Graceful Handling

    @Test("Unreadable Safari Bookmarks.plist and History.db gracefully report fullDiskAccessRequired without crashing")
    func safariPermissionDeniedReportsFullDiskAccessRequired() async throws {
        // Root bypasses POSIX 000 read permissions; skip chmod check only if accidentally run as uid 0.
        guard Darwin.geteuid() != 0 else { return }

        let sandbox = try TestSandbox()
        defer { sandbox.cleanup() }

        // Create both Chrome (readable) and Safari (then locked with chmod 000) to verify isolation.
        let webkitMicros: Int64 = (1_781_524_800 + 11_644_473_600) * 1_000_000
        try sandbox.createChromeFixture(
            profileName: "Default",
            uniqueBookmarkCount: 5,
            sharedBookmarkURL: nil,
            unsafeBookmarkURLs: [],
            bookmarkDateWebKitMicros: webkitMicros,
            uniqueHistoryCount: 5,
            sharedHistoryURL: nil,
            sharedHistoryVisits: 1,
            sharedHistoryWebKitMicros: webkitMicros,
            unsafeHistoryURLs: [],
            useWALMode: false
        )
        try sandbox.createSafariFixture(
            uniqueBookmarkCount: 3,
            sharedBookmarkURL: nil,
            unsafeBookmarkURLs: [],
            bookmarkDate: Date(timeIntervalSince1970: 1_785_000_000),
            uniqueHistoryCount: 3,
            sharedHistoryURL: nil,
            sharedHistoryVisits: 1,
            sharedHistoryCoreDataSeconds: Date(timeIntervalSince1970: 1_785_000_000).timeIntervalSinceReferenceDate,
            unsafeHistoryURLs: [],
            plistFormat: .binary
        )

        let safariBookmarksURL = sandbox.safariDir.appendingPathComponent("Bookmarks.plist")
        let safariHistoryURL = sandbox.safariDir.appendingPathComponent("History.db")

        // Lock Safari Bookmarks.plist with chmod 000 and guarantee restoration in defer.
        #expect(safariBookmarksURL.path.withCString { Darwin.chmod($0, mode_t(0o000)) } == 0)
        #expect(safariHistoryURL.path.withCString { Darwin.chmod($0, mode_t(0o000)) } == 0)
        defer {
            _ = safariBookmarksURL.path.withCString { Darwin.chmod($0, mode_t(0o600)) }
            _ = safariHistoryURL.path.withCString { Darwin.chmod($0, mode_t(0o600)) }
        }

        let coordinator = BrowserMigrationCoordinator(
            dataDirectory: sandbox.dataDir,
            homeDirectory: sandbox.homeDir
        )

        let profiles = coordinator.discoverProfiles()
        let safariProfile = try #require(profiles.first { $0.browser == .safari })
        #expect(safariProfile.requiresFullDiskAccess == true)

        // Direct migrate(profile:) must throw `.fullDiskAccessRequired` cleanly without crashing.
        do {
            _ = try await coordinator.migrate(profile: safariProfile)
            Issue.record("Expected BrowserMigrationError.fullDiskAccessRequired for unreadable Safari files")
        } catch let error as BrowserMigrationError {
            switch error {
            case .fullDiskAccessRequired(let browser, let path, let guidance):
                #expect(browser == .safari)
                #expect(path.contains("Safari"))
                #expect(guidance.contains("完整磁碟取用權限"))
                #expect(error.localizedDescription.contains("Safari"))
            default:
                Issue.record("Expected .fullDiskAccessRequired, got \(error)")
            }
        }

        // Verify History.db alone being chmod 000 (while Bookmarks.plist is readable) ALSO reports .fullDiskAccessRequired.
        _ = safariBookmarksURL.path.withCString { Darwin.chmod($0, mode_t(0o600)) }
        do {
            _ = try await coordinator.migrate(profile: safariProfile)
            Issue.record("Expected .fullDiskAccessRequired when Safari History.db is unreadable")
        } catch let error as BrowserMigrationError {
            guard case .fullDiskAccessRequired(let browser, let path, _) = error else {
                Issue.record("Expected .fullDiskAccessRequired for History.db, got \(error)")
                return
            }
            #expect(browser == .safari)
            #expect(path.hasSuffix("History.db"))
        }

        // Batch migrateAllAvailable() succeeds for Chrome while isolating Safari's FDA failure.
        let batchResults = await coordinator.migrateAllAvailable()
        #expect(batchResults.count == 2)
        let chromeSuccess = batchResults.contains { result in
            if case .success(let report) = result { return report.browser == .chrome && report.importedBookmarksCount == 5 }
            return false
        }
        let safariFailure = batchResults.contains { result in
            if case .failure(.fullDiskAccessRequired(let browser, _, _)) = result { return browser == .safari }
            return false
        }
        #expect(chromeSuccess == true)
        #expect(safariFailure == true)

        // Verify locking the entire Safari directory (simulating macOS TCC directory-level block) also degrades gracefully.
        _ = safariHistoryURL.path.withCString { Darwin.chmod($0, mode_t(0o600)) }
        #expect(sandbox.safariDir.path.withCString { Darwin.chmod($0, mode_t(0o000)) } == 0)
        defer {
            _ = sandbox.safariDir.path.withCString { Darwin.chmod($0, mode_t(0o700)) }
        }

        let dirBlockedProfiles = coordinator.discoverProfiles()
        let dirBlockedSafari = try #require(dirBlockedProfiles.first { $0.browser == .safari })
        #expect(dirBlockedSafari.requiresFullDiskAccess == true)
        do {
            _ = try await coordinator.migrate(profile: dirBlockedSafari)
            Issue.record("Expected .fullDiskAccessRequired when Safari directory itself is unreadable")
        } catch let error as BrowserMigrationError {
            guard case .fullDiskAccessRequired(let browser, _, _) = error else {
                Issue.record("Expected .fullDiskAccessRequired for locked Safari dir, got \(error)")
                return
            }
            #expect(browser == .safari)
        }
    }

    // MARK: - 3. Strict Prohibition on Accessing Password Vaults (`Login Data`) & Cookie Databases

    @Test("Discovery and migration strictly never touch Login Data, Cookies, or Web Data files")
    func neverTouchesLoginDataOrCookieDatabases() async throws {
        let sandbox = try TestSandbox()
        defer { sandbox.cleanup() }

        let webkitMicros: Int64 = (1_781_524_800 + 11_644_473_600) * 1_000_000
        try sandbox.createChromeFixture(
            profileName: "Default",
            uniqueBookmarkCount: 4,
            sharedBookmarkURL: nil,
            unsafeBookmarkURLs: [],
            bookmarkDateWebKitMicros: webkitMicros,
            uniqueHistoryCount: 4,
            sharedHistoryURL: nil,
            sharedHistoryVisits: 2,
            sharedHistoryWebKitMicros: webkitMicros,
            unsafeHistoryURLs: [],
            useWALMode: false
        )

        // Plant honeypot credential & cookie files in Chrome's profile directory and lock them with chmod 000.
        // If discovery or parsing attempted to open them, either permissions would fail or sentinel strings would leak.
        let chromeDefaultDir = sandbox.chromeDir.appendingPathComponent("Default", isDirectory: true)
        let sentinelSecret = "PRISM_HONEYPOT_CREDENTIAL_NEVER_READ_999"
        let forbiddenNames = ["Login Data", "Cookies", "Web Data", "Local State"]
        var lockedURLs: [URL] = []

        for name in forbiddenNames {
            let fileURL = chromeDefaultDir.appendingPathComponent(name)
            try sentinelSecret.write(to: fileURL, atomically: true, encoding: .utf8)
            if Darwin.geteuid() != 0 {
                _ = fileURL.path.withCString { Darwin.chmod($0, mode_t(0o000)) }
                lockedURLs.append(fileURL)
            }
        }
        defer {
            for url in lockedURLs {
                _ = url.path.withCString { Darwin.chmod($0, mode_t(0o600)) }
            }
        }

        let coordinator = BrowserMigrationCoordinator(
            dataDirectory: sandbox.dataDir,
            homeDirectory: sandbox.homeDir
        )

        let profiles = coordinator.discoverProfiles()
        #expect(profiles.count == 1)
        let chromeProfile = try #require(profiles.first)
        #expect(chromeProfile.requiresFullDiskAccess == false)

        // Verify no discovered path ever points to Login Data, Cookies, or Web Data.
        let allPaths = [chromeProfile.bookmarksPath, chromeProfile.historyPath, chromeProfile.sidebarPath]
            .compactMap(\.?.lastPathComponent)
        for pathName in allPaths {
            #expect(!forbiddenNames.contains(pathName))
        }

        let report = try await coordinator.migrate(profile: chromeProfile)
        #expect(report.importedBookmarksCount == 4)
        #expect(report.importedHistoryCount == 4)

        // Verify persisted JSON contains zero credential sentinel strings.
        let persistedURL = sandbox.dataDir.appendingPathComponent("bookmarks-history.json")
        let persistedContent = try String(contentsOf: persistedURL, encoding: .utf8)
        #expect(!persistedContent.contains(sentinelSecret))

        // Direct parser call targeting Login Data MUST be rejected with `.forbiddenSensitiveFile`.
        let loginDataURL = chromeDefaultDir.appendingPathComponent("Login Data")
        do {
            _ = try ChromeBookmarkHistoryParser.parseHistoryDatabase(at: loginDataURL)
            Issue.record("Expected forbiddenSensitiveFile when explicitly passing Login Data")
        } catch let error as BrowserMigrationError {
            guard case .forbiddenSensitiveFile(let path) = error else {
                Issue.record("Expected .forbiddenSensitiveFile, got \(error)")
                return
            }
            #expect(path.hasSuffix("Login Data"))
        }
    }

    // MARK: - 4. Edge Cases: XML Safari Plist, Empty SQLite History, WAL Uncheckpointed Visits & Legacy Schema

    @Test("Handles XML Safari Bookmarks.plist, Safari History.db without visit_count column, and empty SQLite history tables cleanly")
    func edgeCasesXmlPlistFallbackSchemaAndEmptyHistory() async throws {
        let sandbox = try TestSandbox()
        defer { sandbox.cleanup() }

        // 1) Safari XML plist + History.db omitting `visit_count` column on `history_items`.
        try FileManager.default.createDirectory(at: sandbox.safariDir, withIntermediateDirectories: true)
        let xmlPlistURL = sandbox.safariDir.appendingPathComponent("Bookmarks.plist")
        let plistDict: [String: Any] = [
            "WebBookmarkType": "WebBookmarkTypeList",
            "Children": [
                [
                    "WebBookmarkType": "WebBookmarkTypeList",
                    "Title": "Favorites",
                    "Children": [
                        [
                            "WebBookmarkType": "WebBookmarkTypeLeaf",
                            "URLString": "https://webkit.org/blog/",
                            "URIDictionary": ["title": "WebKit Blog"],
                        ]
                    ],
                ]
            ],
        ]
        let xmlData = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0)
        try xmlData.write(to: xmlPlistURL)

        let safariHistoryURL = sandbox.safariDir.appendingPathComponent("History.db")
        let visitTime = Date(timeIntervalSince1970: 1_786_000_000).timeIntervalSinceReferenceDate
        let legacySafariSQL = """
            BEGIN TRANSACTION;
            CREATE TABLE history_items (id INTEGER PRIMARY KEY, url TEXT NOT NULL);
            CREATE TABLE history_visits (id INTEGER PRIMARY KEY, history_item INTEGER NOT NULL, visit_time REAL NOT NULL, title TEXT);
            INSERT INTO history_items (id, url) VALUES (1, 'https://developer.apple.com/documentation');
            INSERT INTO history_visits (id, history_item, visit_time, title) VALUES (1, 1, \(visitTime - 100), 'Old Title');
            INSERT INTO history_visits (id, history_item, visit_time, title) VALUES (2, 1, \(visitTime), 'Apple Developer Documentation');
            COMMIT;
            """
        try TestSandbox.executeSQLite(databaseURL: safariHistoryURL, sql: legacySafariSQL)

        // 2) Chrome with an empty `urls` table (verifies empty stdout from `sqlite3 -json` yields 0 entries, not decode error).
        let chromeDefaultDir = sandbox.chromeDir.appendingPathComponent("Default", isDirectory: true)
        try FileManager.default.createDirectory(at: chromeDefaultDir, withIntermediateDirectories: true)
        let chromeEmptyHistoryURL = chromeDefaultDir.appendingPathComponent("History")
        try TestSandbox.executeSQLite(
            databaseURL: chromeEmptyHistoryURL,
            sql: "CREATE TABLE urls (id INTEGER PRIMARY KEY, url TEXT, title TEXT, visit_count INTEGER, last_visit_time INTEGER);"
        )

        let coordinator = BrowserMigrationCoordinator(
            dataDirectory: sandbox.dataDir,
            homeDirectory: sandbox.homeDir
        )
        let results = await coordinator.migrateAllAvailable()
        #expect(results.count == 2)

        let snapshot = coordinator.loadStoreSnapshot()
        #expect(snapshot.bookmarks.count == 1)
        #expect(snapshot.bookmarks.first?.folderPath == ["Favorites"])
        #expect(snapshot.bookmarks.first?.url == "https://webkit.org/blog/")
        #expect(snapshot.history.count == 1)
        #expect(snapshot.history.first?.title == "Apple Developer Documentation")
        #expect(snapshot.history.first?.visitCount == 2)
    }

    // MARK: - 5. Brave Browser Discovery, System Subdirectory Filtering, Migration & Security Redlines

    @Test("Brave Browser discovery detects Default and Profile 1, ignores system subdirectories, imports bookmarks & history with URL sanitization, and never touches Login Data / Cookies / Web Data")
    func braveBrowserDiscoveryMigrationAndSecurityRedlines() async throws {
        let sandbox = try TestSandbox()
        defer { sandbox.cleanup() }

        let braveDate = Date(timeIntervalSince1970: 1_783_000_000)
        let braveWebKitMicros: Int64 = (1_783_000_000 + 11_644_473_600) * 1_000_000
        let braveOlderMicros: Int64 = (1_782_000_000 + 11_644_473_600) * 1_000_000

        let unsafeBookmarkURLs = [
            "javascript:alert('brave-xss')",
            "data:text/html,<script>evil()</script>",
            "file:///etc/hosts",
            "chrome://settings",
        ]
        let unsafeHistoryURLs = [
            "javascript:void(0)",
            "file:///Users/victim/secret.txt",
            "about:blank",
        ]

        // Create two real Brave profiles (`Default` and `Profile 1`) with overlapping normalized URLs.
        try sandbox.createBraveFixture(
            profileName: "Default",
            uniqueBookmarkCount: 12,
            sharedBookmarkURL: "https://Brave.COM:443/shields/",
            unsafeBookmarkURLs: unsafeBookmarkURLs,
            bookmarkDateWebKitMicros: braveWebKitMicros,
            uniqueHistoryCount: 15,
            sharedHistoryURL: "https://Search.Brave.COM:443/",
            sharedHistoryVisits: 4,
            sharedHistoryWebKitMicros: braveOlderMicros,
            unsafeHistoryURLs: unsafeHistoryURLs,
            useWALMode: true
        )
        try sandbox.createBraveFixture(
            profileName: "Profile 1",
            uniqueBookmarkCount: 8,
            sharedBookmarkURL: "https://brave.com/shields",
            unsafeBookmarkURLs: Array(unsafeBookmarkURLs.prefix(2)),
            bookmarkDateWebKitMicros: braveWebKitMicros,
            uniqueHistoryCount: 10,
            sharedHistoryURL: "https://search.brave.com",
            sharedHistoryVisits: 6,
            sharedHistoryWebKitMicros: braveWebKitMicros,
            unsafeHistoryURLs: Array(unsafeHistoryURLs.prefix(1)),
            useWALMode: false
        )

        // Create Brave non-profile system subdirectories (even planting dummy Bookmarks inside) to verify strict exclusion.
        let ignoredSystemDirs = [
            "BraveWallet",
            "Safe Browsing",
            "OnDeviceHeadSuggestModel",
            "P3AConfig",
            "MEIPreload",
            "SafetyTips",
            "CertificateRevocation",
            "FileTypePolicies",
            "FileTypesPolicies",
            "PKIMetadata",
            "GPUPersistentCache",
            "NativeMessagingHosts",
            "SSLErrorAssistant",
            "ssle",
            "hyphen-data",
            "zxcvbnData",
            "AutofillStates",
            "Crowd Deny",
            "First Party Sets",
            "origin_trials",
            "tpcd",
            "Subresource Filter",
            "Trust Token Key Commitments",
        ]
        for dirName in ignoredSystemDirs {
            let sysDir = sandbox.braveDir.appendingPathComponent(dirName, isDirectory: true)
            try FileManager.default.createDirectory(at: sysDir, withIntermediateDirectories: true)
            let dummyBookmarks = Data("{\"version\":1,\"roots\":{\"bookmark_bar\":{\"type\":\"folder\",\"name\":\"Bar\",\"children\":[{\"type\":\"url\",\"name\":\"Should Ignore\",\"url\":\"https://ignored.example.com/\"}]}}}".utf8)
            try dummyBookmarks.write(to: sysDir.appendingPathComponent("Bookmarks"))
        }

        // Plant honeypot credential / cookie / autofill databases in Brave Default and lock them with chmod 000.
        let braveDefaultDir = sandbox.braveDir.appendingPathComponent("Default", isDirectory: true)
        let sentinelSecret = "BRAVE_HONEYPOT_SECRET_DO_NOT_READ_777"
        let forbiddenFiles = ["Login Data", "Cookies", "Web Data"]
        var lockedURLs: [URL] = []
        for fileName in forbiddenFiles {
            let fileURL = braveDefaultDir.appendingPathComponent(fileName)
            try sentinelSecret.write(to: fileURL, atomically: true, encoding: .utf8)
            if Darwin.geteuid() != 0 {
                _ = fileURL.path.withCString { Darwin.chmod($0, mode_t(0o000)) }
                lockedURLs.append(fileURL)
            }
        }
        defer {
            for url in lockedURLs {
                _ = url.path.withCString { Darwin.chmod($0, mode_t(0o600)) }
            }
        }

        // Verify MigrationBrowserKind.brave metadata.
        #expect(MigrationBrowserKind.brave.displayName == "Brave 瀏覽器")
        #expect(MigrationBrowserKind.brave.symbolName == "shield.lefthalf.filled")

        let coordinator = BrowserMigrationCoordinator(
            dataDirectory: sandbox.dataDir,
            homeDirectory: sandbox.homeDir
        )

        let discovered = coordinator.discoverProfiles()
        #expect(discovered.count == 2)
        #expect(discovered.map(\.browser) == [.brave, .brave])
        #expect(discovered.map(\.profileName) == ["Default", "Profile 1"])
        #expect(discovered.map(\.id) == ["brave:Default", "brave:Profile 1"])
        #expect(discovered.allSatisfy { !$0.requiresFullDiskAccess })
        for profile in discovered {
            let surfacedNames = [profile.bookmarksPath, profile.historyPath, profile.sidebarPath]
                .compactMap(\.?.lastPathComponent)
            for forbidden in forbiddenFiles {
                #expect(!surfacedNames.contains(forbidden))
            }
        }

        let results = await coordinator.migrateAllAvailable()
        #expect(results.count == 2)

        var reports: [MigrationReport] = []
        for result in results {
            switch result {
            case .success(let report):
                reports.append(report)
            case .failure(let error):
                Issue.record("Unexpected Brave migration failure: \(error.localizedDescription)")
            }
        }
        #expect(reports.count == 2)
        #expect(reports.allSatisfy { $0.browser == .brave })

        let importedBookmarks = reports.reduce(0) { $0 + $1.importedBookmarksCount }
        let dedupBookmarks = reports.reduce(0) { $0 + $1.deduplicatedBookmarksCount }
        let importedHistory = reports.reduce(0) { $0 + $1.importedHistoryCount }
        let mergedHistory = reports.reduce(0) { $0 + $1.mergedHistoryCount }
        let skippedUnsafe = reports.reduce(0) { $0 + $1.skippedUnsafeUrlsCount }

        // Default: 12 unique + 1 shared = 13 bookmarks, 15 unique + 1 shared = 16 history, 4+3=7 unsafe
        // Profile 1: 8 unique + 1 deduped shared = 8 new bookmarks, 10 unique + 1 merged shared = 10 new history, 2+1=3 unsafe
        #expect(importedBookmarks == 21)
        #expect(dedupBookmarks == 1)
        #expect(importedHistory == 26)
        #expect(mergedHistory == 1)
        #expect(skippedUnsafe == 10)

        let snapshot = coordinator.loadStoreSnapshot()
        #expect(snapshot.bookmarks.count == 21)
        #expect(snapshot.history.count == 26)
        #expect(snapshot.bookmarks.allSatisfy { $0.sourceBrowser == .brave })
        #expect(snapshot.history.allSatisfy { $0.sourceBrowser == .brave })
        #expect(snapshot.bookmarks.contains { $0.url.contains("ignored.example.com") } == false)

        let mergedBraveSearch = try #require(
            snapshot.history.first {
                MigrationURLSanitizer.normalizedKey(for: $0.url) == "https://search.brave.com"
            }
        )
        #expect(mergedBraveSearch.visitCount == 10)
        #expect(abs((mergedBraveSearch.lastVisitedAt?.timeIntervalSince1970 ?? 0) - braveDate.timeIntervalSince1970) < 0.01)

        // Verify persisted 0600 file contains no honeypot secrets and no unsafe URLs.
        let persistedURL = sandbox.dataDir.appendingPathComponent("bookmarks-history.json")
        let persistedRaw = try String(contentsOf: persistedURL, encoding: .utf8)
        #expect(!persistedRaw.contains(sentinelSecret))
        #expect(!persistedRaw.contains("javascript:"))
        #expect(!persistedRaw.contains("file:///"))
        #expect(!persistedRaw.contains("ignored.example.com"))

        let attrs = try FileManager.default.attributesOfItem(atPath: persistedURL.path)
        let posixMode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
        #expect((posixMode & 0o777) == 0o600)
    }

    // MARK: - 6. BookmarkHistoryStore Management APIs (recordVisit / removeBookmark / removeHistoryEntry / clearHistory)

    @Test("BookmarkHistoryStore recordVisit, removeBookmark, removeHistoryEntry, and clearHistory enforce URL sanitization and 0600 atomic persistence")
    func bookmarkHistoryStoreManagementAPIs() throws {
        let sandbox = try TestSandbox()
        defer { sandbox.cleanup() }

        let store = BookmarkHistoryStore(dataDirectory: sandbox.dataDir)
        let t0 = Date(timeIntervalSince1970: 1_780_000_000)
        let t1 = Date(timeIntervalSince1970: 1_780_001_000)
        let t2 = Date(timeIntervalSince1970: 1_780_002_000)
        let t3 = Date(timeIntervalSince1970: 1_780_003_000)

        // Seed bookmarks and a nil-timestamp history entry.
        try store.merge(
            bookmarks: [
                ImportedBookmark(
                    url: "https://Swift.ORG:443/documentation/",
                    title: "Swift Docs",
                    folderPath: ["Bookmarks Bar"],
                    sourceBrowser: .brave,
                    dateAdded: t0
                ),
                ImportedBookmark(
                    url: "https://rust-lang.org/",
                    title: "Rust",
                    folderPath: ["Bookmarks Bar"],
                    sourceBrowser: .brave,
                    dateAdded: t0
                ),
            ],
            history: [
                ImportedHistoryEntry(
                    url: "https://no-timestamp.example.com/page",
                    title: "No Timestamp",
                    visitCount: 2,
                    lastVisitedAt: nil,
                    sourceBrowser: .brave
                )
            ]
        )

        // 1) recordVisit ignores unsafe/non-http(s) URLs without mutating the store.
        try store.recordVisit(url: "javascript:alert(1)", title: "Evil", visitedAt: t1)
        try store.recordVisit(url: "file:///etc/passwd", title: "Local", visitedAt: t1)
        try store.recordVisit(url: "about:blank", title: "Blank", visitedAt: t1)
        #expect(store.snapshot().history.count == 1)

        // 2) recordVisit creates new entries, deduplicates normalized URLs, increments visitCount,
        //    keeps newer lastVisitedAt, updates non-empty title (while preserving title on blank updates), and moves to front.
        try store.recordVisit(url: "https://alpha.example.com/docs/", title: "Alpha Initial", visitedAt: t1)
        try store.recordVisit(url: "https://beta.example.com/", title: "Beta Page", visitedAt: t2)
        try store.recordVisit(url: "https://ALPHA.EXAMPLE.COM:443/docs", title: "Alpha Updated", visitedAt: t3)
        // Visiting with an older timestamp and blank title must NOT regress timestamp or wipe existing title.
        try store.recordVisit(url: "https://alpha.example.com/docs", title: "   ", visitedAt: t0)

        let afterRecord = store.snapshot()
        #expect(afterRecord.history.count == 3)
        #expect(MigrationURLSanitizer.normalizedKey(for: afterRecord.history[0].url) == "https://alpha.example.com/docs")
        #expect(afterRecord.history[0].visitCount == 3)
        #expect(afterRecord.history[0].title == "Alpha Updated")
        #expect(abs((afterRecord.history[0].lastVisitedAt?.timeIntervalSince1970 ?? 0) - t3.timeIntervalSince1970) < 0.01)

        // 3) removeBookmark matches by normalized URL key and rejects unsafe URLs cleanly.
        #expect(try store.removeBookmark(url: "javascript:alert(1)") == false)
        #expect(try store.removeBookmark(url: "https://nonexistent.example.com/") == false)
        #expect(try store.removeBookmark(url: "https://swift.org/documentation") == true)
        #expect(try store.removeBookmark(url: "https://swift.org/documentation") == false)
        #expect(store.snapshot().bookmarks.count == 1)
        #expect(store.snapshot().bookmarks.first?.url == "https://rust-lang.org/")

        // 4) removeHistoryEntry matches by normalized URL key.
        #expect(try store.removeHistoryEntry(url: "file:///etc/hosts") == false)
        #expect(try store.removeHistoryEntry(url: "https://BETA.EXAMPLE.COM:443") == true)
        #expect(try store.removeHistoryEntry(url: "https://beta.example.com") == false)
        #expect(store.snapshot().history.count == 2)

        // Add one older history entry (t0) so cutoffDate selectively removes >= t2 and nil timestamps while preserving t0.
        try store.recordVisit(url: "https://older.example.com/archive", title: "Older Entry", visitedAt: t0)
        #expect(store.snapshot().history.count == 3)

        // 5) clearHistory(since:) removes `lastVisitedAt == nil || lastVisitedAt >= cutoffDate` and preserves older + bookmarks.
        let clearedSinceT2 = try store.clearHistory(since: t2)
        #expect(clearedSinceT2 == 2) // `alpha` (t3 >= t2) and `no-timestamp` (nil) removed; `older` (t0) kept
        let afterCutoff = store.snapshot()
        #expect(afterCutoff.history.count == 1)
        #expect(afterCutoff.history.first?.url == "https://older.example.com/archive")
        #expect(afterCutoff.bookmarks.count == 1)

        // Verify disk reload & 0600 permissions reflect every mutation atomically.
        let persistedURL = sandbox.dataDir.appendingPathComponent("bookmarks-history.json")
        let attrs = try FileManager.default.attributesOfItem(atPath: persistedURL.path)
        let posixMode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
        #expect((posixMode & 0o777) == 0o600)

        let reloadedStore = BookmarkHistoryStore(dataDirectory: sandbox.dataDir)
        let reloaded = reloadedStore.snapshot()
        #expect(reloaded.bookmarks.count == 1)
        #expect(reloaded.bookmarks.first?.url == "https://rust-lang.org/")
        #expect(reloaded.history.count == 1)
        #expect(reloaded.history.first?.url == "https://older.example.com/archive")

        // 6) clearHistory(since: nil) removes all remaining history while leaving bookmarks intact.
        let clearedAll = try reloadedStore.clearHistory(since: nil)
        #expect(clearedAll == 1)
        #expect(try reloadedStore.clearHistory(since: nil) == 0)

        let reloadedAfterClearAll = BookmarkHistoryStore(dataDirectory: sandbox.dataDir).snapshot()
        #expect(reloadedAfterClearAll.history.isEmpty)
        #expect(reloadedAfterClearAll.bookmarks.count == 1)
    }

    // MARK: - 7. Brave Nested Folders, Original Names, History Title Enrichment & BookmarksBarView NSMenu/Overflow

    @Test("Brave nested folders preserve exact original names, folder hierarchy, recursive NSMenu submenus, and overflow menu")
    @MainActor
    func braveNestedFoldersOriginalTitlesAndBookmarksBarHierarchy() async throws {
        _ = NSApplication.shared
        let sandbox = try TestSandbox()
        defer { sandbox.cleanup() }

        let braveDefault = sandbox.braveDir.appendingPathComponent("Default", isDirectory: true)
        try FileManager.default.createDirectory(at: braveDefault, withIntermediateDirectories: true)

        let webkitMicros: Int64 = (1_784_000_000 + 11_644_473_600) * 1_000_000
        let bookmarksJSON: [String: Any] = [
            "version": 1,
            "roots": [
                "bookmark_bar": [
                    "type": "folder",
                    "name": "書籤列",
                    "children": [
                        [
                            "type": "url",
                            "name": "",
                            "url": "https://www.pinterest.com/",
                            "date_added": String(webkitMicros),
                        ],
                        [
                            "type": "url",
                            "name": "",
                            "url": "https://unvisited-icon.example.org/home",
                            "date_added": String(webkitMicros),
                        ],
                        [
                            "type": "folder",
                            "name": "平台",
                            "children": [
                                [
                                    "type": "url",
                                    "name": "ImgBB — 上載圖片",
                                    "url": "https://imgbb.com/",
                                    "date_added": String(webkitMicros),
                                ],
                                [
                                    "type": "folder",
                                    "name": "AI 工具",
                                    "children": [
                                        [
                                            "type": "url",
                                            "name": "OpenCode | 開源 AI 編碼代理",
                                            "url": "https://opencode.ai/",
                                            "date_added": String(webkitMicros),
                                        ],
                                    ],
                                ],
                            ],
                        ],
                        [
                            "type": "folder",
                            "name": "Work",
                            "children": [
                                [
                                    "type": "url",
                                    "name": "規劃文件（VN） - Google Drive",
                                    "url": "https://drive.google.com/file/d/plan-vn",
                                    "date_added": String(webkitMicros),
                                ],
                            ],
                        ],
                        [
                            "type": "url",
                            "name": "測試用例完整版 - Google 試算表",
                            "url": "https://docs.google.com/spreadsheets/d/test-case",
                            "date_added": String(webkitMicros),
                        ],
                    ],
                ],
                "other": [
                    "type": "folder",
                    "name": "其他書籤",
                    "children": [
                        [
                            "type": "folder",
                            "name": "影音",
                            "children": [
                                [
                                    "type": "url",
                                    "name": "獨立電影清單",
                                    "url": "https://cinema.example.com/list",
                                    "date_added": String(webkitMicros),
                                ],
                            ],
                        ],
                    ],
                ],
                "synced": [
                    "type": "folder",
                    "name": "行動版書籤",
                    "children": [
                        [
                            "type": "url",
                            "name": "週末閱讀書單",
                            "url": "https://reading.example.com/weekend",
                            "date_added": String(webkitMicros),
                        ],
                    ],
                ],
            ],
        ]

        let bmData = try JSONSerialization.data(withJSONObject: bookmarksJSON, options: [])
        try bmData.write(to: braveDefault.appendingPathComponent("Bookmarks"))

        // Provide Brave History so the blank-name Pinterest icon bookmark resolves its real site title.
        let historySQL = """
            BEGIN TRANSACTION;
            CREATE TABLE urls (id INTEGER PRIMARY KEY, url TEXT NOT NULL, title TEXT, visit_count INTEGER NOT NULL, last_visit_time INTEGER NOT NULL);
            INSERT INTO urls (id, url, title, visit_count, last_visit_time) VALUES (1, 'https://www.pinterest.com/', 'Pinterest', 12, \(webkitMicros));
            COMMIT;
            """
        try TestSandbox.executeSQLite(
            databaseURL: braveDefault.appendingPathComponent("History"),
            sql: historySQL
        )

        let coordinator = BrowserMigrationCoordinator(
            dataDirectory: sandbox.dataDir,
            homeDirectory: sandbox.homeDir
        )
        let profiles = coordinator.discoverProfiles()
        let braveProfile = try #require(profiles.first { $0.browser == .brave })
        let report = try await coordinator.migrate(profile: braveProfile)
        #expect(report.importedBookmarksCount == 8)

        let snapshot = coordinator.loadStoreSnapshot()
        // Blank-name bookmark enriched by History keeps `isIconOnly = true` and gets readable title `"Pinterest"`.
        let pinterest = try #require(snapshot.bookmarks.first { $0.url == "https://www.pinterest.com/" })
        #expect(pinterest.title == "Pinterest")
        #expect(pinterest.isIconOnly == true)
        #expect(pinterest.folderPath == ["書籤列"])

        // Blank-name bookmark without History entry falls back cleanly to host.
        let unvisited = try #require(snapshot.bookmarks.first { $0.url == "https://unvisited-icon.example.org/home" })
        #expect(unvisited.title == "unvisited-icon.example.org")
        #expect(unvisited.isIconOnly == true)

        // Nested folders preserve exact Chinese/English original titles and full paths.
        let nestedAI = try #require(snapshot.bookmarks.first { $0.url == "https://opencode.ai/" })
        #expect(nestedAI.title == "OpenCode | 開源 AI 編碼代理")
        #expect(nestedAI.folderPath == ["書籤列", "平台", "AI 工具"])
        #expect(nestedAI.isIconOnly == false)

        let otherBookmark = try #require(snapshot.bookmarks.first { $0.url == "https://cinema.example.com/list" })
        #expect(otherBookmark.folderPath == ["其他書籤", "影音"])

        let syncedBookmark = try #require(snapshot.bookmarks.first { $0.url == "https://reading.example.com/weekend" })
        #expect(syncedBookmark.folderPath == ["行動版書籤"])

        // Verify BookmarksBarView folder buttons, nested NSMenu submenus, click dispatch, and narrow overflow.
        let offlineCache = FaviconCache(countLimit: 32, diskCacheDirectory: nil) { _ in Data() }
        let barView = BookmarksBarView(frame: NSRect(x: 0, y: 0, width: 1200, height: 28), faviconCache: offlineCache)
        let delegateSpy = RecordingBookmarksBarDelegate()
        barView.delegate = delegateSpy
        barView.refresh(from: coordinator.store)

        #expect(barView.renderedBookmarkCount == 8)
        #expect(barView.topLevelFolderNames == ["平台", "Work"])
        #expect(barView.otherRootFolders.map(\.name) == ["其他書籤", "行動版書籤"])
        #expect(barView.topLevelBarNodes.count == 5) // 2 top bookmarks + 2 folders + 1 trailing top bookmark

        // Build native NSMenu for "平台" and verify nested "AI 工具" submenu -> bookmark selection dispatches delegate.
        let platformFolder = try #require(barView.topLevelBarNodes.compactMap { node -> BookmarkBarFolder? in
            if case .folder(let f) = node, f.name == "平台" { return f }
            return nil
        }.first)
        let platformMenu = barView.buildMenu(for: platformFolder)
        #expect(platformMenu.items.count == 2)
        #expect(platformMenu.items[0].title == "ImgBB — 上載圖片")
        let aiSubmenu = try #require(platformMenu.items[1].submenu)
        #expect(platformMenu.items[1].title == "AI 工具")
        let openCodeMenuItem = try #require(aiSubmenu.items.first)
        #expect(openCodeMenuItem.title == "OpenCode | 開源 AI 編碼代理")
        #expect(barView.simulateSelectMenuItem(openCodeMenuItem) == true)
        #expect(delegateSpy.selectedBookmarks.last?.url == "https://opencode.ai/")

        // Constrain bar width to verify right-side `»` overflow menu captures overflowing items cleanly.
        barView.frame = NSRect(x: 0, y: 0, width: 220, height: 28)
        barView.layoutSubtreeIfNeeded()
        #expect(barView.isOverflowButtonVisible == true)
        #expect(!barView.overflowNodes.isEmpty)
        let overflowMenu = barView.buildOverflowMenu()
        #expect(!overflowMenu.items.isEmpty)
    }

    // MARK: - 8. Re-Importing Brave Repairs Previously Degraded Host Titles & Folder Paths

    @Test("Re-importing Brave overwrites previously degraded host titles, empty folderPath, and missing faviconURL without duplicating entries")
    func reimportingBraveRepairsDegradedTitlesAndFolders() async throws {
        let sandbox = try TestSandbox()
        defer { sandbox.cleanup() }

        // 1) Seed a legacy on-disk JSON (without `faviconURL`/`isIconOnly` fields) containing bad host-only titles
        //    and missing folderPath to verify backwards-compatible decode AND re-import overwrite repair.
        let legacyJSON = """
            {
              "bookmarks": [
                {
                  "dateAdded": "2026-06-15T12:00:00.000Z",
                  "folderPath": [],
                  "sourceBrowser": "brave",
                  "title": "www.pinterest.com",
                  "url": "https://www.pinterest.com/"
                },
                {
                  "dateAdded": "2026-06-15T12:00:00.000Z",
                  "folderPath": ["舊資料夾"],
                  "sourceBrowser": "brave",
                  "title": "docs.craft.do",
                  "url": "https://docs.craft.do/guide"
                },
                {
                  "dateAdded": "2026-06-15T12:00:00.000Z",
                  "folderPath": ["BookmarksBar", "Reading"],
                  "sourceBrowser": "safari",
                  "title": "Swift Official Blog",
                  "url": "https://www.swift.org/blog/"
                }
              ],
              "history": [],
              "schemaVersion": 1,
              "updatedAt": "2026-06-15T12:00:00.000Z"
            }
            """
        let storeFileURL = sandbox.dataDir.appendingPathComponent("bookmarks-history.json")
        try Data(legacyJSON.utf8).write(to: storeFileURL)

        let braveDefault = sandbox.braveDir.appendingPathComponent("Default", isDirectory: true)
        try FileManager.default.createDirectory(at: braveDefault, withIntermediateDirectories: true)

        let webkitMicros: Int64 = (1_785_000_000 + 11_644_473_600) * 1_000_000
        let updatedBookmarksJSON: [String: Any] = [
            "version": 1,
            "roots": [
                "bookmark_bar": [
                    "type": "folder",
                    "name": "書籤列",
                    "children": [
                        [
                            "type": "folder",
                            "name": "設計靈感",
                            "children": [
                                [
                                    "type": "url",
                                    "name": "Pinterest 視覺靈感庫",
                                    "url": "https://www.pinterest.com/",
                                    "date_added": String(webkitMicros),
                                ],
                                [
                                    "type": "url",
                                    "name": "Craft 專案手冊",
                                    "url": "https://docs.craft.do/guide",
                                    "date_added": String(webkitMicros),
                                ],
                            ],
                        ],
                        [
                            "type": "url",
                            "name": "Swift Duplicate From Brave",
                            "url": "https://www.swift.org/blog/",
                            "date_added": String(webkitMicros),
                        ],
                    ],
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: updatedBookmarksJSON)
            .write(to: braveDefault.appendingPathComponent("Bookmarks"))

        let coordinator = BrowserMigrationCoordinator(
            dataDirectory: sandbox.dataDir,
            homeDirectory: sandbox.homeDir
        )
        let before = coordinator.loadStoreSnapshot()
        #expect(before.bookmarks.count == 3)
        #expect(before.bookmarks.first { $0.url == "https://www.pinterest.com/" }?.title == "www.pinterest.com")

        let braveProfile = try #require(coordinator.discoverProfiles().first { $0.browser == .brave })
        let report = try await coordinator.migrate(profile: braveProfile)
        #expect(report.importedBookmarksCount == 0)
        #expect(report.deduplicatedBookmarksCount == 3)

        // Reload from disk with a brand-new store to confirm durable 0600 overwrite.
        let reloadedStore = BookmarkHistoryStore(dataDirectory: sandbox.dataDir)
        let after = reloadedStore.snapshot()
        #expect(after.bookmarks.count == 3)

        let repairedPinterest = try #require(after.bookmarks.first { $0.url == "https://www.pinterest.com/" })
        #expect(repairedPinterest.title == "Pinterest 視覺靈感庫")
        #expect(repairedPinterest.folderPath == ["書籤列", "設計靈感"])
        #expect(repairedPinterest.isIconOnly == false)

        let repairedCraft = try #require(after.bookmarks.first { $0.url == "https://docs.craft.do/guide" })
        #expect(repairedCraft.title == "Craft 專案手冊")
        #expect(repairedCraft.folderPath == ["書籤列", "設計靈感"])

        // Existing non-degraded Safari bookmark keeps its original title & folder hierarchy.
        let preservedSafari = try #require(after.bookmarks.first { $0.url == "https://www.swift.org/blog/" })
        #expect(preservedSafari.title == "Swift Official Blog")
        #expect(preservedSafari.folderPath == ["BookmarksBar", "Reading"])

        let attrs = try FileManager.default.attributesOfItem(atPath: storeFileURL.path)
        let posixMode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
        #expect((posixMode & 0o777) == 0o600)
    }

    // MARK: - 9. Brave Favicons SQLite Read-Only Import, Disk Persistence & Multi-Source Fallback Cache

    @Test("Brave Favicons SQLite imports real PNG icons to 0600 disk cache offline, supports multi-source fallback, and rejects private hosts & sensitive files")
    @MainActor
    func braveFaviconsSQLiteImportAndFaviconCacheFallback() async throws {
        _ = NSApplication.shared
        let sandbox = try TestSandbox()
        defer { sandbox.cleanup() }

        let braveDefault = sandbox.braveDir.appendingPathComponent("Default", isDirectory: true)
        try FileManager.default.createDirectory(at: braveDefault, withIntermediateDirectories: true)

        let webkitMicros: Int64 = (1_785_000_000 + 11_644_473_600) * 1_000_000
        let bookmarksJSON: [String: Any] = [
            "version": 1,
            "roots": [
                "bookmark_bar": [
                    "type": "folder",
                    "name": "書籤列",
                    "children": [
                        [
                            "type": "url",
                            "name": "GitHub",
                            "url": "https://github.com/apple/swift",
                            "date_added": String(webkitMicros),
                        ],
                        [
                            "type": "url",
                            "name": "GitHub Issues",
                            "url": "https://github.com/issues",
                            "date_added": String(webkitMicros),
                        ],
                    ],
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: bookmarksJSON)
            .write(to: braveDefault.appendingPathComponent("Bookmarks"))

        let samplePNG = try TestSandbox.makeValidPNGData()
        let pngHex = samplePNG.map { String(format: "%02X", $0) }.joined()
        let faviconsSQL = """
            BEGIN TRANSACTION;
            CREATE TABLE icon_mapping (id INTEGER PRIMARY KEY, page_url LONGVARCHAR NOT NULL, icon_id INTEGER, page_url_type INTEGER DEFAULT 0);
            CREATE TABLE favicons (id INTEGER PRIMARY KEY, url LONGVARCHAR NOT NULL, icon_type INTEGER DEFAULT 1);
            CREATE TABLE favicon_bitmaps (id INTEGER PRIMARY KEY, icon_id INTEGER NOT NULL, last_updated INTEGER DEFAULT 0, image_data BLOB, width INTEGER DEFAULT 0, height INTEGER DEFAULT 0, last_requested INTEGER DEFAULT 0);
            INSERT INTO favicons (id, url, icon_type) VALUES (10, 'https://github.githubassets.com/favicons/favicon.png', 1);
            INSERT INTO icon_mapping (id, page_url, icon_id, page_url_type) VALUES (1, 'https://github.com/apple/swift', 10, 0);
            INSERT INTO favicon_bitmaps (id, icon_id, last_updated, image_data, width, height, last_requested) VALUES (1, 10, 100, X'\(pngHex)', 32, 32, 100);
            COMMIT;
            """
        try TestSandbox.executeSQLite(
            databaseURL: braveDefault.appendingPathComponent("Favicons"),
            sql: faviconsSQL
        )

        // Ensure honeypot Login Data / Cookies still trigger zero access and explicit rejection.
        let loginDataURL = braveDefault.appendingPathComponent("Login Data")
        try "HONEYPOT".write(to: loginDataURL, atomically: true, encoding: .utf8)
        do {
            _ = try ChromeBookmarkHistoryParser.parseFaviconsDatabase(
                at: loginDataURL,
                forBookmarks: [
                    ImportedBookmark(
                        url: "https://github.com/apple/swift",
                        title: "GitHub",
                        folderPath: ["書籤列"],
                        sourceBrowser: .brave,
                        dateAdded: nil
                    )
                ]
            )
            Issue.record("Expected forbiddenSensitiveFile when passing Login Data to parseFaviconsDatabase")
        } catch let error as BrowserMigrationError {
            guard case .forbiddenSensitiveFile = error else {
                Issue.record("Expected .forbiddenSensitiveFile, got \(error)")
                return
            }
        }

        let coordinator = BrowserMigrationCoordinator(
            dataDirectory: sandbox.dataDir,
            homeDirectory: sandbox.homeDir
        )
        let profile = try #require(coordinator.discoverProfiles().first { $0.browser == .brave })
        #expect(profile.faviconsPath?.lastPathComponent == "Favicons")

        let report = try await coordinator.migrate(profile: profile)
        #expect(report.importedBookmarksCount == 2)

        let snapshot = coordinator.loadStoreSnapshot()
        let swiftRepo = try #require(snapshot.bookmarks.first { $0.url == "https://github.com/apple/swift" })
        #expect(swiftRepo.faviconURL == "https://github.githubassets.com/favicons/favicon.png")

        // Verify offline disk hit (both exact page URL AND sibling host URL) with zero network calls!
        let migratedFaviconsDir = try #require(coordinator.store.faviconsDirectoryURL)
        let offlineCache = FaviconCache(countLimit: 64, diskCacheDirectory: nil) { _ in
            Issue.record("Unexpected network fetch when migrated Brave favicon already exists on disk")
            return Data()
        }
        offlineCache.registerDiskCacheDirectory(migratedFaviconsDir)

        let exactIcon = offlineCache.cachedFavicon(
            forPageURL: "https://github.com/apple/swift",
            explicitIconURL: swiftRepo.faviconURL
        )
        #expect(exactIcon != nil)
        #expect(exactIcon?.isTemplate == false)

        let hostFallbackIcon = offlineCache.cachedFavicon(forPageURL: "https://github.com/issues")
        #expect(hostFallbackIcon != nil)
        #expect(hostFallbackIcon?.isTemplate == false)

        // Verify network multi-source fallback skips invalid HTML `/favicon.ico`, succeeds via Google S2,
        // and persists to disk for subsequent offline cache instances.
        let netCacheDir = sandbox.rootDir.appendingPathComponent("net-favicons", isDirectory: true)
        actor RequestLog {
            var urls: [String] = []
            func record(_ url: String) { urls.append(url) }
            func all() -> [String] { urls }
        }
        let log = RequestLog()
        let fallbackCache = FaviconCache(countLimit: 64, diskCacheDirectory: netCacheDir) { url in
            await log.record(url.absoluteString)
            if url.path == "/favicon.ico" {
                return Data("<html>404 Not Found</html>".utf8)
            }
            if url.host == "www.google.com" && url.path == "/s2/favicons" {
                return samplePNG
            }
            return Data()
        }

        let fallbackOutcome: (loaded: Bool, isTemplate: Bool) = await withCheckedContinuation { continuation in
            fallbackCache.loadFavicon(forPageURL: "https://news.ycombinator.com/newest") { img in
                continuation.resume(returning: (img != nil, img?.isTemplate ?? true))
            }
        }
        #expect(fallbackOutcome.loaded == true)
        #expect(fallbackOutcome.isTemplate == false)

        let requestedURLs = await log.all()
        #expect(requestedURLs.contains("https://news.ycombinator.com/favicon.ico"))
        #expect(requestedURLs.contains { $0.hasPrefix("https://www.google.com/s2/favicons?") })

        // Cold restart of a brand-new FaviconCache pointing at `netCacheDir` hits disk with zero network calls.
        let coldDiskCache = FaviconCache(countLimit: 64, diskCacheDirectory: netCacheDir) { _ in
            Issue.record("Expected disk cache hit without network request")
            return Data()
        }
        #expect(coldDiskCache.cachedFavicon(forPageURL: "https://news.ycombinator.com/newest") != nil)

        // Verify private/loopback hosts NEVER generate external Google S2 or DuckDuckGo requests.
        let localCandidates = FaviconCache.candidateFaviconURLs(forPageURL: "http://127.0.0.1:8080/dashboard")
        #expect(localCandidates.count == 1)
        #expect(localCandidates.first?.absoluteString == "http://127.0.0.1:8080/favicon.ico")
        #expect(localCandidates.allSatisfy { $0.host != "www.google.com" && $0.host != "icons.duckduckgo.com" })
    }

    // MARK: - 10. Multi-Profile Manager (Create, Edit, Switch, Guest, Keychain Sign-In/Out, Delete Guard & 0600 Persistence)

    @Test("BrowserProfileManager creates, edits, switches, isolates storage, enforces Keychain zero-plaintext sign-in, supports Guest mode, and protects the last profile")
    @MainActor
    func multiProfileLifecycleIsolationAndKeychainSecurity() throws {
        let sandbox = try TestSandbox()
        defer { sandbox.cleanup() }

        let keychainBackend = InMemoryTestKeychainBackend(service: "com.projectprism.test.profiles")
        let keychain = KeychainStore(backend: keychainBackend)
        let center = NotificationCenter()

        final class NotificationRecorder: @unchecked Sendable {
            var switchedProfileIDs: [String] = []
            var guestRequestedIDs: [String] = []
        }
        let recorder = NotificationRecorder()
        let switchToken = center.addObserver(
            forName: BrowserProfileBroadcast.didChangeActiveProfileNotification,
            object: nil,
            queue: nil
        ) { notification in
            if let id = notification.userInfo?[BrowserProfileBroadcast.profileIDUserInfoKey] as? String {
                recorder.switchedProfileIDs.append(id)
            }
        }
        let guestToken = center.addObserver(
            forName: BrowserProfileBroadcast.didRequestGuestWindowNotification,
            object: nil,
            queue: nil
        ) { notification in
            if let id = notification.userInfo?[BrowserProfileBroadcast.profileIDUserInfoKey] as? String {
                recorder.guestRequestedIDs.append(id)
            }
        }
        defer {
            center.removeObserver(switchToken)
            center.removeObserver(guestToken)
        }

        let manager = BrowserProfileManager(
            baseDataDirectory: sandbox.dataDir,
            keychainStore: keychain,
            notificationCenter: center
        )

        // 1) Initial state guarantees one built-in default profile and forbids deleting the last profile.
        #expect(manager.profiles.count == 1)
        #expect(manager.activeProfile.id == BrowserProfile.defaultProfileID)
        #expect(manager.activeProfile.name == "個人")
        #expect(manager.activeProfile.storageDirectoryName == "Default")
        do {
            _ = try manager.deleteProfile(id: BrowserProfile.defaultProfileID)
            Issue.record("Expected cannotDeleteLastProfile when only one profile exists")
        } catch let error as BrowserProfileError {
            #expect(error == .cannotDeleteLastProfile)
        }

        // 2) Create a second profile with isolated CEF/bookmark/preference storage directories.
        let work = try manager.createProfile(
            name: "工作",
            avatarColorHex: 0xFF5522,
            iconName: "briefcase.fill",
            switchImmediately: false
        )
        #expect(manager.profiles.count == 2)
        #expect(work.name == "工作")
        #expect(work.avatarColorHex == 0xFF5522)
        #expect(work.avatarColorHexString == "#FF5522")
        #expect(work.iconName == "briefcase.fill")
        #expect(work.storageDirectoryName == "Profile-1")

        let defaultPaths = manager.storagePaths(for: manager.activeProfile)
        let workPaths = try manager.ensureStorageDirectoriesExist(for: work)
        #expect(defaultPaths.cefCacheDirectory != workPaths.cefCacheDirectory)
        #expect(defaultPaths.bookmarksDirectory != workPaths.bookmarksDirectory)
        #expect(defaultPaths.preferencesSuiteName != workPaths.preferencesSuiteName)
        #expect(FileManager.default.fileExists(atPath: workPaths.cefCacheDirectory.path))
        #expect(FileManager.default.fileExists(atPath: workPaths.bookmarksDirectory.path))

        // 3) Edit name / color / icon and switch active profile.
        let editedWork = try manager.updateProfile(
            id: work.id,
            name: "研發工作",
            avatarColorHex: 0x2FBF71,
            iconName: "laptopcomputer"
        )
        #expect(editedWork.name == "研發工作")
        #expect(editedWork.avatarColorHex == 0x2FBF71)
        #expect(editedWork.iconName == "laptopcomputer")

        _ = try manager.switchProfile(to: work.id)
        #expect(manager.activeProfile.id == work.id)
        #expect(recorder.switchedProfileIDs.last == work.id)

        // 4) Local account sign-in persists non-secret label/email in 0600 JSON while keeping secret token ONLY in Keychain.
        let secretSessionToken = "PRISM_SECRET_SESSION_TOKEN_NEVER_ON_DISK_98765"
        let signedIn = try manager.signIn(
            profileID: work.id,
            accountLabel: "Alex Chen",
            email: "alex@example.com",
            sessionToken: secretSessionToken
        )
        #expect(signedIn.isSignedIn == true)
        #expect(signedIn.accountLabel == "Alex Chen")
        #expect(signedIn.email == "alex@example.com")
        #expect(manager.hasStoredSessionCredential(for: work.id) == true)

        // Invalid email format must be rejected.
        do {
            _ = try manager.signIn(profileID: work.id, accountLabel: "Alex", email: "not-an-email")
            Issue.record("Expected invalidAccountInput for malformed email")
        } catch let error as BrowserProfileError {
            if case .invalidAccountInput = error {
                // Expected
            } else {
                Issue.record("Expected .invalidAccountInput, got \(error)")
            }
        }

        // Verify 0600 permissions and ZERO plaintext secret leakage in profiles.json.
        let profilesFile = sandbox.dataDir.appendingPathComponent(BrowserProfileManager.defaultFileName)
        let attrs = try FileManager.default.attributesOfItem(atPath: profilesFile.path)
        let posixMode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
        #expect((posixMode & 0o777) == 0o600)
        let rawProfilesJSON = try String(contentsOf: profilesFile, encoding: .utf8)
        #expect(!rawProfilesJSON.contains(secretSessionToken))
        #expect(rawProfilesJSON.contains("alex@example.com"))

        // 5) Guest profile is ephemeral, never saved into profiles.json, and cleans up its temp directory on close.
        let guest = manager.createGuestProfile()
        #expect(guest.isGuest == true)
        #expect(recorder.guestRequestedIDs.last == guest.id)
        let guestPaths = try manager.ensureStorageDirectoriesExist(for: guest)
        #expect(FileManager.default.fileExists(atPath: guestPaths.rootDirectory.path))
        let jsonAfterGuest = try String(contentsOf: profilesFile, encoding: .utf8)
        #expect(!jsonAfterGuest.contains(guest.id))
        manager.closeGuestProfile(id: guest.id)
        #expect(!FileManager.default.fileExists(atPath: guestPaths.rootDirectory.path))

        // 6) Restart durability: brand-new manager reloads all persistent profiles & active selection from disk.
        let restartedManager = BrowserProfileManager(
            baseDataDirectory: sandbox.dataDir,
            keychainStore: keychain,
            notificationCenter: center
        )
        #expect(restartedManager.profiles.count == 2)
        #expect(restartedManager.activeProfile.id == work.id)
        #expect(restartedManager.activeProfile.isSignedIn == true)
        #expect(restartedManager.activeProfile.email == "alex@example.com")

        // 7) Sign-out clears account metadata & deletes Keychain secret.
        let signedOut = try restartedManager.signOut(profileID: work.id)
        #expect(signedOut.isSignedIn == false)
        #expect(signedOut.email == nil)
        #expect(restartedManager.hasStoredSessionCredential(for: work.id) == false)

        // 8) Deleting the currently active profile falls back cleanly to default profile & cleans up storage files.
        _ = try restartedManager.deleteProfile(id: work.id, removeStorageFiles: true)
        #expect(restartedManager.profiles.count == 1)
        #expect(restartedManager.activeProfile.id == BrowserProfile.defaultProfileID)
        #expect(recorder.switchedProfileIDs.last == BrowserProfile.defaultProfileID)
        #expect(!FileManager.default.fileExists(atPath: workPaths.rootDirectory.path))
    }

    // MARK: - 11. Bookmarks Bar Brave 1:1 Right-Click Context Menus & Integration Callbacks

    @Test("BookmarksBarView builds Brave 1:1 right-click context menus for bookmarks, folders, and empty bar areas and dispatches all callbacks")
    @MainActor
    func bookmarksBarBrave1To1ContextMenusAndCallbacks() throws {
        _ = NSApplication.shared
        let previousLanguage = BrowserLocalization.shared.currentLanguage
        BrowserLocalization.shared.setLanguage(.zhHant, persist: false)
        defer { BrowserLocalization.shared.setLanguage(previousLanguage, persist: false) }

        let sandbox = try TestSandbox()
        defer { sandbox.cleanup() }

        let store = BookmarkHistoryStore(dataDirectory: sandbox.dataDir)
        let topBookmark = try #require(
            try store.addBookmark(
                url: "https://www.pinterest.com/",
                title: "Pinterest",
                folderPath: ["書籤列"],
                sourceBrowser: .brave,
                isIconOnly: false
            )
        )
        _ = try store.addBookmark(
            url: "https://swift.org/",
            title: "Swift",
            folderPath: ["書籤列", "開發"],
            sourceBrowser: .brave
        )
        _ = try store.addBookmark(
            url: "https://www.rust-lang.org/",
            title: "Rust",
            folderPath: ["書籤列", "開發", "底層"],
            sourceBrowser: .brave
        )

        let center = NotificationCenter()
        let isolatedPasteboard = NSPasteboard.withUniqueName()
        defer { isolatedPasteboard.releaseGlobally() }

        let offlineCache = FaviconCache(countLimit: 32, diskCacheDirectory: nil) { _ in Data() }
        let barView = BookmarksBarView(
            frame: NSRect(x: 0, y: 0, width: 1200, height: 28),
            faviconCache: offlineCache,
            notificationCenter: center
        )
        barView.bookmarkPasteboard = isolatedPasteboard

        var openedNewTabs: [String] = []
        var openedNewWindows: [String] = []
        var openedSidePanel: [String] = []
        var openedIncognito: [String] = []
        var managerOpenCount = 0
        var activeMode: BookmarksBarDisplayMode = .always
        var allButtonVisible = true

        barView.onOpenURLInNewTab = { openedNewTabs.append($0) }
        barView.onOpenURLInNewWindow = { openedNewWindows.append($0) }
        barView.onOpenURLInSidePanel = { openedSidePanel.append($0) }
        barView.onOpenURLInIncognitoWindow = { openedIncognito.append($0) }
        barView.onOpenBookmarkManager = { managerOpenCount += 1 }
        barView.currentBookmarksBarModeProvider = { activeMode }
        barView.onChangeBookmarksBarMode = { activeMode = $0 }
        barView.isAllBookmarksButtonVisibleProvider = { allButtonVisible }
        barView.onToggleAllBookmarksButton = { allButtonVisible = $0 }

        barView.refresh(from: store)
        #expect(barView.isTrailingAllBookmarksButtonDisplayed == true)

        // 1) Verify exact Brave 1:1 bookmark right-click menu structure, grouping, separators & initial Paste disabled state.
        let bmMenu = barView.buildBookmarkContextMenu(for: topBookmark)
        let titlesOrSep = bmMenu.items.map { $0.isSeparatorItem ? "---" : $0.title }
        #expect(titlesOrSep == [
            "在新分頁中開啟",
            "在新視窗中開啟",
            "在側邊欄開啟",
            "在無痕視窗中開啟",
            "---",
            "編輯…",
            "---",
            "剪下",
            "複製",
            "貼上",
            "---",
            "刪除",
            "---",
            "新增網頁…",
            "新增資料夾…",
            "---",
            "開啟書籤管理員",
            "顯示書籤列",
            "顯示所有書籤按鈕",
        ])

        let pasteItemBeforeCopy = try #require(bmMenu.items.first { $0.title == "貼上" })
        #expect(pasteItemBeforeCopy.isEnabled == false)

        // Dispatch all open-target & management items directly through the menu actions.
        #expect(barView.simulateContextMenuItem(bmMenu.items[0]) == true)
        #expect(barView.simulateContextMenuItem(bmMenu.items[1]) == true)
        #expect(barView.simulateContextMenuItem(bmMenu.items[2]) == true)
        #expect(barView.simulateContextMenuItem(bmMenu.items[3]) == true)
        #expect(openedNewTabs == ["https://www.pinterest.com/"])
        #expect(openedNewWindows == ["https://www.pinterest.com/"])
        #expect(openedSidePanel == ["https://www.pinterest.com/"])
        #expect(openedIncognito == ["https://www.pinterest.com/"])

        let managerItem = try #require(bmMenu.items.first { $0.title == "開啟書籤管理員" })
        #expect(barView.simulateContextMenuItem(managerItem) == true)
        #expect(managerOpenCount == 1)

        // Verify "顯示書籤列" submenu checkmarks and mode selection callback.
        let showBarSubmenu = try #require(bmMenu.items.first { $0.title == "顯示書籤列" }?.submenu)
        #expect(showBarSubmenu.items.map(\.title) == ["永遠顯示", "僅在新分頁顯示", "永不顯示"])
        #expect(showBarSubmenu.items[0].state == .on)
        #expect(showBarSubmenu.items[1].state == .off)
        #expect(barView.simulateContextMenuItem(showBarSubmenu.items[1]) == true)
        #expect(activeMode == .newTabOnly)

        // Verify "顯示所有書籤按鈕" checkmark & live visibility toggle.
        let toggleAllItem = try #require(bmMenu.items.first { $0.title == "顯示所有書籤按鈕" })
        #expect(toggleAllItem.state == .on)
        #expect(barView.simulateContextMenuItem(toggleAllItem) == true)
        #expect(allButtonVisible == false)
        #expect(barView.isTrailingAllBookmarksButtonDisplayed == false)

        // 2) Verify folder right-click menu ("在新分頁中開啟全部 (2)", Rename, Delete folder, Add page/folder, Paste).
        let devFolder = try #require(barView.topLevelBarNodes.compactMap { node -> BookmarkBarFolder? in
            if case .folder(let f) = node, f.name == "開發" { return f }
            return nil
        }.first)
        let folderMenu = barView.buildFolderContextMenu(for: devFolder)
        let openAllItem = try #require(folderMenu.items.first)
        #expect(openAllItem.title == "在新分頁中開啟全部 (2)")
        #expect(openAllItem.isEnabled == true)
        #expect(folderMenu.items.contains { $0.title == "重新命名…" })
        #expect(folderMenu.items.contains { $0.title == "刪除資料夾" })

        openedNewTabs.removeAll()
        #expect(barView.simulateContextMenuItem(openAllItem) == true)
        #expect(openedNewTabs == ["https://swift.org/", "https://www.rust-lang.org/"])

        // 3) Verify empty bar area context menu structure.
        let emptyMenu = barView.buildEmptyAreaContextMenu()
        #expect(emptyMenu.items.contains { $0.title == "貼上" })
        #expect(emptyMenu.items.contains { $0.title == "新增網頁…" })
        #expect(emptyMenu.items.contains { $0.title == "新增資料夾…" })
        #expect(emptyMenu.items.contains { $0.title == "開啟書籤管理員" })
        #expect(emptyMenu.items.contains { $0.title == "顯示書籤列" })
        #expect(emptyMenu.items.contains { $0.title == "顯示所有書籤按鈕" })
    }

    // MARK: - 12. Bookmarks Bar Context Menu CRUD (Edit/Icon-Only, Cut/Copy/Paste, Delete, Add Page, Empty Folders, Rename/Delete Folder)

    @Test("BookmarksBarView & BookmarkHistoryStore support editing (including icon-only), cut/copy/paste, deleting, adding pages & empty folders, and folder rename/delete with 0600 durability")
    @MainActor
    func bookmarksBarContextMenuCRUDCustomEmptyFoldersAndPersistence() throws {
        _ = NSApplication.shared
        let sandbox = try TestSandbox()
        defer { sandbox.cleanup() }

        let store = BookmarkHistoryStore(dataDirectory: sandbox.dataDir)
        let center = NotificationCenter()
        let isolatedPasteboard = NSPasteboard.withUniqueName()
        defer { isolatedPasteboard.releaseGlobally() }

        let offlineCache = FaviconCache(countLimit: 32, diskCacheDirectory: nil) { _ in Data() }
        let barView = BookmarksBarView(
            frame: NSRect(x: 0, y: 0, width: 1200, height: 28),
            faviconCache: offlineCache,
            notificationCenter: center
        )
        barView.bookmarkPasteboard = isolatedPasteboard
        barView.refresh(from: store)

        // 1) Add an empty folder on a brand-new empty bar -> immediately visible & persisted in `customFolders`.
        let emptyFolderPath = try #require(
            barView.performAddFolder(name: "待整理", inParentFolderPath: ["書籤列"])
        )
        #expect(emptyFolderPath == ["書籤列", "待整理"])
        #expect(barView.topLevelFolderNames == ["待整理"])
        #expect(store.snapshot().customFolders == [["書籤列", "待整理"]])

        // Restart durability: brand-new store reloads the empty folder cleanly with 0600 permissions.
        let reloadedWithEmptyFolder = BookmarkHistoryStore(dataDirectory: sandbox.dataDir)
        #expect(reloadedWithEmptyFolder.snapshot().customFolders == [["書籤列", "待整理"]])

        // 2) Add web pages (auto-completing bare domain, rejecting dangerous schemes).
        #expect(barView.performAddPage(title: "Evil", url: "javascript:alert(1)", inFolderPath: ["書籤列"]) == nil)
        #expect(barView.performAddPage(title: "Local", url: "file:///etc/passwd", inFolderPath: ["書籤列"]) == nil)
        let addedSwift = try #require(
            barView.performAddPage(title: "Swift 官方", url: "swift.org", inFolderPath: ["書籤列"])
        )
        #expect(addedSwift.url == "https://swift.org")
        #expect(addedSwift.title == "Swift 官方")
        #expect(addedSwift.isIconOnly == false)

        // 3) Edit bookmark: change title, URL, and move into folder; then blank title to enable compact `isIconOnly`.
        let edited = try #require(
            barView.performEditBookmark(
                addedSwift,
                newTitle: "Swift 文件",
                newURL: "https://docs.swift.org/",
                newFolderPath: ["書籤列", "待整理"]
            )
        )
        #expect(edited.title == "Swift 文件")
        #expect(edited.url == "https://docs.swift.org/")
        #expect(edited.folderPath == ["書籤列", "待整理"])
        #expect(edited.isIconOnly == false)

        let iconOnlyEdited = try #require(
            barView.performEditBookmark(
                edited,
                newTitle: "   ",
                newURL: "https://docs.swift.org/",
                newFolderPath: ["書籤列", "待整理"]
            )
        )
        #expect(iconOnlyEdited.isIconOnly == true)
        #expect(iconOnlyEdited.title == "Swift 文件") // preserves readable tooltip/menu title

        // 4) Copy, Cut, and Paste (both internal bookmark clipboard & external URL on pasteboard).
        barView.performCopyBookmark(iconOnlyEdited)
        #expect(barView.canPasteBookmark() == true)
        #expect(isolatedPasteboard.string(forType: .string) == "https://docs.swift.org/")

        let cutSucceeded = barView.performCutBookmark(iconOnlyEdited)
        #expect(cutSucceeded == true)
        #expect(store.snapshot().bookmarks.isEmpty)
        #expect(barView.canPasteBookmark() == true)

        let pastedBack = try #require(barView.performPasteBookmark(intoFolderPath: ["書籤列", "待整理"]))
        #expect(pastedBack.url == "https://docs.swift.org/")
        #expect(pastedBack.isIconOnly == true)
        #expect(store.snapshot().bookmarks.count == 1)

        // Paste external URL copied outside Prism.
        isolatedPasteboard.clearContents()
        isolatedPasteboard.setString("https://developer.apple.com/documentation", forType: .string)
        #expect(barView.canPasteBookmark() == true)
        let pastedExternal = try #require(barView.performPasteBookmark(intoFolderPath: ["書籤列", "待整理", "參考"]))
        #expect(pastedExternal.url == "https://developer.apple.com/documentation")
        #expect(pastedExternal.folderPath == ["書籤列", "待整理", "參考"])

        // 5) Rename folder cascades cleanly to direct bookmarks, nested subfolder bookmarks, and customFolders.
        let nestedEmptySub = try #require(
            barView.performAddFolder(name: "空子夾", inParentFolderPath: ["書籤列", "待整理"])
        )
        #expect(nestedEmptySub == ["書籤列", "待整理", "空子夾"])

        let folderToRename = try #require(barView.topLevelBarNodes.compactMap { node -> BookmarkBarFolder? in
            if case .folder(let f) = node, f.name == "待整理" { return f }
            return nil
        }.first)
        let renamedPath = try #require(barView.performRenameFolder(folderToRename, to: "精選開發"))
        #expect(renamedPath == ["書籤列", "精選開發"])
        #expect(barView.topLevelFolderNames == ["精選開發"])

        let afterRename = BookmarkHistoryStore(dataDirectory: sandbox.dataDir).snapshot()
        #expect(afterRename.bookmarks.allSatisfy { $0.folderPath.starts(with: ["書籤列", "精選開發"]) })
        #expect(afterRename.customFolders.contains(["書籤列", "精選開發"]))
        #expect(afterRename.customFolders.contains(["書籤列", "精選開發", "空子夾"]))
        #expect(!afterRename.customFolders.contains(["書籤列", "待整理"]))

        // 6) Delete single bookmark removes only that bookmark; Delete folder removes remaining nested bookmarks & folders.
        #expect(barView.performDeleteBookmark(pastedBack) == true)
        #expect(store.snapshot().bookmarks.count == 1)

        let folderToDelete = try #require(barView.topLevelBarNodes.compactMap { node -> BookmarkBarFolder? in
            if case .folder(let f) = node, f.name == "精選開發" { return f }
            return nil
        }.first)
        let deletedInFolder = barView.performDeleteFolder(folderToDelete)
        #expect(deletedInFolder == 1)

        let afterDelete = BookmarkHistoryStore(dataDirectory: sandbox.dataDir).snapshot()
        #expect(afterDelete.bookmarks.isEmpty)
        #expect(afterDelete.customFolders.isEmpty)
        #expect(barView.topLevelFolderNames.isEmpty)

        // Verify strict 0600 permissions on persisted file.
        let persistedURL = sandbox.dataDir.appendingPathComponent("bookmarks-history.json")
        let attrs = try FileManager.default.attributesOfItem(atPath: persistedURL.path)
        let posixMode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
        #expect((posixMode & 0o777) == 0o600)
    }

    // MARK: - 12. BMUI-01 Brave-Style Bookmark Editor Modal, Interactive Folder Tree & Inline New Folder

    @Test("BMUI-01: Interactive 3-root folder tree expands/collapses nested folders, persists inline new folders, moves bookmarks with icon-only blank name, and centers modal backdrop with CEF focus notifications")
    @MainActor
    func braveStyleBookmarkEditorModalFolderTreeInlineFolderAndFocusHandoff() throws {
        _ = NSApplication.shared
        let sandbox = try TestSandbox()
        defer { sandbox.cleanup() }

        let store = BookmarkHistoryStore(dataDirectory: sandbox.dataDir)
        let notifCenter = NotificationCenter()
        let offlineCache = FaviconCache(countLimit: 16, diskCacheDirectory: nil) { _ in Data() }
        let barView = BookmarksBarView(
            frame: NSRect(x: 0, y: 0, width: 1100, height: 28),
            faviconCache: offlineCache,
            notificationCenter: notifCenter
        )

        // Seed nested folders across all 3 standard roots (`書籤列`, `其他書籤`, `行動版書籤`).
        let framerBM = try #require(
            try store.addBookmark(
                url: "https://gjellerup.framer.website/zh/",
                title: "Gjellerup",
                folderPath: ["書籤列"]
            )
        )
        _ = try store.addBookmark(
            url: "https://imgbb.com/",
            title: "ImgBB",
            folderPath: ["書籤列", "平台"]
        )
        _ = try store.addBookmark(
            url: "https://opencode.ai/",
            title: "OpenCode",
            folderPath: ["書籤列", "平台", "AI 工具"]
        )
        _ = try store.addBookmark(
            url: "https://linear.app/",
            title: "Linear",
            folderPath: ["書籤列", "Work"]
        )
        _ = try store.addBookmark(
            url: "https://cinema.example.com/",
            title: "Indie Cinema",
            folderPath: ["其他書籤", "影音"]
        )
        _ = try store.addBookmark(
            url: "https://reading.example.com/",
            title: "Weekend Reading",
            folderPath: ["行動版書籤"]
        )
        _ = try store.addFolder(path: ["書籤列", "軟體"])
        barView.refresh(from: store)

        // 1) Interactive folder tree builds all 3 standard roots, defaults to expanding `書籤列`,
        //    and supports multi-level expand/collapse.
        var confirmedResult: BookmarkEditorResult?
        let vm = BookmarkEditorViewModel(
            mode: .editBookmark(framerBM),
            bookmarks: barView.bookmarks,
            customFolders: barView.customFolders,
            onCreateInlineFolder: { parentPath, folderName in
                barView.performAddFolder(name: folderName, inParentFolderPath: parentPath)
            },
            onConfirm: { result in
                confirmedResult = result
            }
        )

        #expect(vm.roots.count == 3)
        #expect(vm.roots[0].path == ["書籤列"])
        #expect(vm.roots[1].path == ["其他書籤"])
        #expect(vm.roots[2].path == ["行動版書籤"])
        #expect(vm.selectedFolderPath == ["書籤列"])

        // Default visible rows: 書籤列 (expanded) -> 平台, Work, 軟體 -> 其他書籤 (collapsed) -> 行動版書籤.
        let initialRowPaths = vm.visibleFolderRows.map(\.node.path)
        #expect(initialRowPaths == [
            ["書籤列"],
            ["書籤列", "平台"],
            ["書籤列", "Work"],
            ["書籤列", "軟體"],
            ["其他書籤"],
            ["行動版書籤"],
        ])

        // Expand nested folder `平台` -> reveals depth-2 child `AI 工具`.
        let platformNodeID = BookmarkEditorFolderNode.nodeID(for: ["書籤列", "平台"])
        vm.toggleExpand(nodeID: platformNodeID)
        let expandedPaths = vm.visibleFolderRows.map(\.node.path)
        #expect(expandedPaths.contains(["書籤列", "平台", "AI 工具"]))
        let aiRow = try #require(vm.visibleFolderRows.first { $0.node.path == ["書籤列", "平台", "AI 工具"] })
        #expect(aiRow.depth == 2)

        // Collapse `平台` again -> `AI 工具` hides cleanly.
        vm.toggleExpand(nodeID: platformNodeID)
        #expect(!vm.visibleFolderRows.map(\.node.path).contains(["書籤列", "平台", "AI 工具"]))

        // Expand `其他書籤` -> reveals `影音`.
        vm.toggleExpand(nodeID: BookmarkEditorFolderNode.nodeID(for: ["其他書籤"]))
        #expect(vm.visibleFolderRows.map(\.node.path).contains(["其他書籤", "影音"]))

        // 2) Inline "新資料夾" creation persists immediately to BookmarkHistoryStore and selects new folder.
        vm.selectFolder(path: ["書籤列", "Work"])
        vm.beginInlineNewFolder()
        #expect(vm.isEditingInlineNewFolder == true)
        #expect(vm.inlineNewFolderParentPath == ["書籤列", "Work"])
        vm.inlineNewFolderName = "客戶提案"

        let createdPath = vm.commitInlineNewFolder()
        #expect(createdPath == ["書籤列", "Work", "客戶提案"])
        #expect(vm.isEditingInlineNewFolder == false)
        #expect(vm.selectedFolderPath == ["書籤列", "Work", "客戶提案"])
        #expect(vm.visibleFolderRows.map(\.node.path).contains(["書籤列", "Work", "客戶提案"]))

        let reloadedFoldersAfterInline = BookmarkHistoryStore(dataDirectory: sandbox.dataDir).snapshot().customFolders
        #expect(reloadedFoldersAfterInline.contains(["書籤列", "Work", "客戶提案"]))

        // 3) Unsafe URL is rejected inline without crashing; blank name saves as icon-only + moves across folders.
        vm.nameText = "   "
        vm.urlText = "javascript:alert(1)"
        #expect(vm.submit() == false)
        #expect(vm.validationError != nil)
        #expect(confirmedResult == nil)

        vm.urlText = "https://gjellerup.framer.website/zh/"
        #expect(vm.submit() == true)
        #expect(vm.validationError == nil)

        guard case let .editBookmark(orig, newTitle, newURL, newFolderPath) = confirmedResult else {
            Issue.record("Expected .editBookmark result")
            return
        }
        #expect(orig.url == framerBM.url)
        #expect(newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(newURL == "https://gjellerup.framer.website/zh/")
        #expect(newFolderPath == ["書籤列", "Work", "客戶提案"])

        // Apply confirmed edit through BookmarksBarView and verify persisted cross-folder move + icon-only flag.
        let editedBM = try #require(
            barView.performEditBookmark(
                orig,
                newTitle: newTitle,
                newURL: newURL,
                newFolderPath: newFolderPath
            )
        )
        #expect(editedBM.isIconOnly == true)
        #expect(editedBM.folderPath == ["書籤列", "Work", "客戶提案"])

        let persistedAfterMove = BookmarkHistoryStore(dataDirectory: sandbox.dataDir).snapshot()
        let movedSaved = try #require(persistedAfterMove.bookmarks.first { $0.url == "https://gjellerup.framer.website/zh/" })
        #expect(movedSaved.isIconOnly == true)
        #expect(movedSaved.folderPath == ["書籤列", "Work", "客戶提案"])

        // 4) BookmarkEditorModalController geometry, centered backdrop panel, appearance sync,
        //    Live CEF focus handoff notifications, and Esc behavior (inline cancel first, then modal dismiss).
        #expect(BookmarkEditorModalController.preferredCardSize(for: .editBookmark(movedSaved)) == NSSize(width: 520, height: 520))
        #expect(BookmarkEditorModalController.preferredCardSize(for: .addBookmark(initialFolderPath: ["書籤列"])) == NSSize(width: 520, height: 520))
        #expect(
            BookmarkEditorModalController.preferredCardSize(
                for: .renameFolder(BookmarkBarFolder(name: "Work", path: ["書籤列", "Work"]))
            ) == NSSize(width: 440, height: 190)
        )

        let overlay = BookmarkEditorModalController.computeOverlayFrame(
            windowFrameInScreen: NSRect(x: 100, y: 80, width: 1200, height: 760),
            cardSize: BookmarkEditorModalController.standardCardSize
        )
        #expect(overlay == NSRect(x: 100, y: 80, width: 1200, height: 760))
        let centeredCard = BookmarkEditorModalController.computeCenteredCardFrame(
            overlaySize: overlay.size,
            cardSize: BookmarkEditorModalController.standardCardSize
        )
        #expect(centeredCard.origin.x == 340)
        #expect(centeredCard.origin.y == 120)

        let hostWindow = NSWindow(
            contentRect: NSRect(x: 120, y: 90, width: 1120, height: 740),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        hostWindow.appearance = NSAppearance(named: .darkAqua)
        hostWindow.contentView?.addSubview(barView)

        let willPresentCounter = LockedCounter()
        let didCloseCounter = LockedCounter()
        let presentToken = notifCenter.addObserver(
            forName: .prismPopoverWillPresentTextInput,
            object: hostWindow,
            queue: nil
        ) { _ in
            willPresentCounter.increment()
        }
        let closeToken = notifCenter.addObserver(
            forName: .prismPopoverDidCloseTextInput,
            object: hostWindow,
            queue: nil
        ) { _ in
            didCloseCounter.increment()
        }
        defer {
            notifCenter.removeObserver(presentToken)
            notifCenter.removeObserver(closeToken)
        }

        barView.presentEditBookmarkDialog(for: movedSaved)
        #expect(barView.editorModalController.isShown == true)
        #expect(willPresentCounter.count == 1)
        #expect(didCloseCounter.count == 0)

        let modalPanel = try #require(barView.editorModalController.panel)
        #expect(modalPanel.isReleasedWhenClosed == false)
        #expect(modalPanel.canBecomeKey == true)
        #expect(modalPanel.appearance?.name == .darkAqua)
        #expect(modalPanel.parent === hostWindow)
        #expect(barView.editorModalController.currentCardSize == NSSize(width: 520, height: 520))

        // Resizing parent window keeps overlay centered and matching the host window bounds.
        hostWindow.setFrame(NSRect(x: 140, y: 110, width: 1240, height: 800), display: false)
        barView.editorModalController.repositionIfShown()
        #expect(barView.editorModalController.currentOverlayFrame == hostWindow.frame)

        // Pressing Esc while inline "新資料夾" is active cancels only inline editing without closing modal.
        let liveVM = try #require(barView.editorModalController.activeViewModel)
        liveVM.beginInlineNewFolder()
        #expect(liveVM.isEditingInlineNewFolder == true)
        #expect(barView.editorModalController.handleEscapeKeyEvent() == true)
        #expect(liveVM.isEditingInlineNewFolder == false)
        #expect(barView.editorModalController.isShown == true)

        // Pressing Esc again dismisses the modal cleanly and broadcasts `.prismPopoverDidCloseTextInput`.
        #expect(barView.editorModalController.handleEscapeKeyEvent() == true)
        #expect(barView.editorModalController.isShown == false)
        #expect(barView.editorModalController.panel == nil)
        #expect(didCloseCounter.count == 1)

        // 5) CR-BMUI-1 regression: Cancel or modal close during active inline "新資料夾" editing MUST NOT persist any folder.
        var unexpectedInlineCreateCount = 0
        let cancelVM = BookmarkEditorViewModel(
            mode: .editBookmark(movedSaved),
            bookmarks: barView.bookmarks,
            customFolders: barView.customFolders,
            onCreateInlineFolder: { _, _ in
                unexpectedInlineCreateCount += 1
                return ["書籤列", "ShouldNotExist"]
            }
        )
        cancelVM.beginInlineNewFolder()
        cancelVM.inlineNewFolderName = "放棄的資料夾"
        #expect(cancelVM.isEditingInlineNewFolder == true)
        cancelVM.cancel()
        #expect(cancelVM.isEditingInlineNewFolder == false)
        // Even if a subsequent focus-loss callback fires `commitInlineNewFolder()`, nothing is written.
        #expect(cancelVM.commitInlineNewFolder() == nil)
        #expect(unexpectedInlineCreateCount == 0)

        let foldersBeforeClose = store.snapshot().customFolders
        barView.presentEditBookmarkDialog(for: movedSaved)
        let closeVM = try #require(barView.editorModalController.activeViewModel)
        closeVM.beginInlineNewFolder()
        closeVM.inlineNewFolderName = "未儲存即關閉"
        #expect(closeVM.isEditingInlineNewFolder == true)
        barView.editorModalController.close()
        #expect(closeVM.isEditingInlineNewFolder == false)
        #expect(barView.editorModalController.isShown == false)
        #expect(store.snapshot().customFolders == foldersBeforeClose)
    }

    // MARK: - 13. BMUI-02 Blank-Name Icon-Only Persistence, HTML <head> Favicon Probe & Live Sync

    @Test("BMUI-02: Blank-name bookmarks always render 28pt icon-only even without favicon, HTML <head> probe resolves apple-touch-icon PNG over SVG & blocks SSRF, and store/bar sync live favicons")
    @MainActor
    func bmui02IconOnlyWidthHtmlHeadFaviconProbeAndLiveStoreBarSync() async throws {
        _ = NSApplication.shared
        let sandbox = try TestSandbox()
        defer { sandbox.cleanup() }

        let samplePNG = try TestSandbox.makeValidPNGData()
        let notifCenter = NotificationCenter()

        // 1) Verify blank-name bookmark ALWAYS renders as 26pt compact icon-only pill even when favicon fails to load.
        let emptyFetcherCache = FaviconCache(
            countLimit: 32,
            diskCacheDirectory: nil,
            notificationCenter: notifCenter
        ) { _ in Data() }

        let store = BookmarkHistoryStore(dataDirectory: sandbox.dataDir)
        let framerURL = "https://gjellerup.framer.website/zh/"
        let framerIconURL = "https://framerusercontent.com/images/mdxiUqd0b0BSwWutKRO8Mno.png"

        let savedBlank = try #require(
            try store.addBookmark(
                url: framerURL,
                title: "",
                folderPath: ["書籤列"],
                sourceBrowser: .brave,
                faviconURL: nil,
                isIconOnly: true
            )
        )
        #expect(savedBlank.isIconOnly == true)

        let siblingFramer = try #require(
            try store.addBookmark(
                url: "https://gjellerup.framer.website/en/work",
                title: "Gjellerup Work",
                folderPath: ["書籤列"],
                sourceBrowser: .brave,
                faviconURL: nil,
                isIconOnly: false
            )
        )
        #expect(siblingFramer.faviconURL == nil)

        let barView = BookmarksBarView(
            frame: NSRect(x: 0, y: 0, width: 1000, height: 28),
            faviconCache: emptyFetcherCache,
            notificationCenter: notifCenter
        )
        barView.refresh(from: store)

        let blankWidth = try #require(barView.renderedButtonPreferredWidth(forBookmarkURL: framerURL))
        #expect(BookmarksBarView.compactIconOnlyButtonWidth == 28)
        #expect(blankWidth == BookmarksBarView.compactIconOnlyButtonWidth)
        #expect(barView.renderedButtonHasRealFavicon(forBookmarkURL: framerURL) == false)

        // Non-icon-only sibling keeps normal title width (> compact icon-only width).
        let namedWidth = try #require(barView.renderedButtonPreferredWidth(forBookmarkURL: siblingFramer.url))
        #expect(namedWidth > 48)

        // 2) Verify HTML `<head>` parser prioritizes `.png` apple-touch-icon over `.svg` icon and strips SSRF private hosts.
        let framerHTML = """
        <!doctype html>
        <html lang="zh">
        <head>
          <meta charset="utf-8">
          <title>Gjellerup | Fintech Product Manager</title>
          <link rel="icon" type="image/svg+xml" href="https://framerusercontent.com/images/icon.svg">
          <link rel="icon" href="http://127.0.0.1:9999/ssrf-steal.png">
          <link rel="apple-touch-icon" sizes="180x180" href="\(framerIconURL)">
          <link rel="shortcut icon" href="/fallback.ico">
        </head>
        <body><h1>Hello</h1></body>
        </html>
        """
        let baseURL = try #require(URL(string: framerURL))
        let extractedLinks = FaviconCache.extractFaviconURLsFromHTMLHead(
            Data(framerHTML.utf8),
            baseURL: baseURL
        )
        #expect(extractedLinks.first?.absoluteString == framerIconURL)
        #expect(extractedLinks.contains { $0.absoluteString == "https://gjellerup.framer.website/fallback.ico" })
        #expect(extractedLinks.last?.absoluteString == "https://framerusercontent.com/images/icon.svg")
        #expect(!extractedLinks.contains { $0.host == "127.0.0.1" })

        // 3) Full `FaviconCache.loadFavicon` pipeline: `/favicon.ico`, Google S2, DuckDuckGo all 404,
        //    HTML `<head>` probe resolves apple-touch-icon PNG, persists 0600 to disk, and broadcasts `.prismFaviconDidUpdate`.
        let diskCacheDir = sandbox.rootDir.appendingPathComponent("framer-favicons", isDirectory: true)

        final class FaviconNotifSpy: @unchecked Sendable {
            private let lock = NSLock()
            private var events: [(pageURL: String?, host: String?, iconURL: String?)] = []
            func record(pageURL: String?, host: String?, iconURL: String?) {
                lock.lock()
                events.append((pageURL, host, iconURL))
                lock.unlock()
            }
            var count: Int {
                lock.lock()
                defer { lock.unlock() }
                return events.count
            }
            var last: (pageURL: String?, host: String?, iconURL: String?)? {
                lock.lock()
                defer { lock.unlock() }
                return events.last
            }
        }
        let notifSpy = FaviconNotifSpy()
        let faviconNotifToken = notifCenter.addObserver(
            forName: .prismFaviconDidUpdate,
            object: nil,
            queue: nil
        ) { notif in
            notifSpy.record(
                pageURL: notif.userInfo?[FaviconCache.pageURLUserInfoKey] as? String,
                host: notif.userInfo?[FaviconCache.hostUserInfoKey] as? String,
                iconURL: notif.userInfo?[FaviconCache.iconURLUserInfoKey] as? String
            )
        }
        defer { notifCenter.removeObserver(faviconNotifToken) }

        let probeCache = FaviconCache(
            countLimit: 32,
            diskCacheDirectory: diskCacheDir,
            notificationCenter: notifCenter
        ) { url in
            if url.absoluteString == framerURL {
                return Data(framerHTML.utf8)
            }
            if url.absoluteString == framerIconURL {
                return samplePNG
            }
            if url.absoluteString.hasSuffix(".svg") {
                return Data("<svg xmlns='http://www.w3.org/2000/svg'></svg>".utf8)
            }
            // `/favicon.ico`, Google S2, DuckDuckGo all return empty/404.
            return Data()
        }

        let probeLoaded: (ok: Bool, isTemplate: Bool) = await withCheckedContinuation { continuation in
            probeCache.loadFavicon(forPageURL: framerURL) { img in
                continuation.resume(returning: (img != nil, img?.isTemplate ?? true))
            }
        }
        #expect(probeLoaded.ok == true)
        #expect(probeLoaded.isTemplate == false)
        #expect(notifSpy.count == 1)
        #expect(notifSpy.last?.pageURL == framerURL)
        #expect(notifSpy.last?.host == "gjellerup.framer.website")
        #expect(notifSpy.last?.iconURL == framerIconURL)

        // Verify 0600 disk persistence across a cold offline cache instance (pageKey + hostKey + iconURL).
        let coldCache = FaviconCache(countLimit: 32, diskCacheDirectory: diskCacheDir) { _ in
            Issue.record("Expected offline disk hit after HTML <head> favicon probe")
            return Data()
        }
        #expect(coldCache.cachedFavicon(forPageURL: framerURL) != nil)
        #expect(coldCache.cachedFavicon(forPageURL: siblingFramer.url) != nil)
        #expect(coldCache.cachedImage(for: framerIconURL) != nil)

        let pageDiskFile = diskCacheDir.appendingPathComponent(
            FaviconCache.diskCacheFileName(forKey: FaviconCache.pageCacheKey(for: framerURL))
        )
        let pageAttrs = try FileManager.default.attributesOfItem(atPath: pageDiskFile.path)
        let pageMode = (pageAttrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
        #expect((pageMode & 0o777) == 0o600)

        // 4) Live CEF `recordResolvedFavicon` persists, broadcasts `.prismFaviconDidUpdate`, and refreshes BookmarksBarView button live.
        let liveBarCache = FaviconCache(
            countLimit: 32,
            diskCacheDirectory: sandbox.rootDir.appendingPathComponent("live-bar-favicons", isDirectory: true),
            notificationCenter: notifCenter
        ) { url in
            if url.absoluteString == framerIconURL {
                return samplePNG
            }
            return Data()
        }
        let liveBarView = BookmarksBarView(
            frame: NSRect(x: 0, y: 0, width: 1000, height: 28),
            faviconCache: liveBarCache,
            notificationCenter: notifCenter
        )
        liveBarView.refresh(from: store)
        #expect(liveBarView.renderedButtonPreferredWidth(forBookmarkURL: framerURL) == BookmarksBarView.compactIconOnlyButtonWidth)

        let recordedLive: Bool = await withCheckedContinuation { continuation in
            liveBarCache.recordResolvedFavicon(forPageURL: framerURL, iconURL: framerIconURL) { img in
                continuation.resume(returning: img != nil)
            }
        }
        #expect(recordedLive == true)
        // Drain main queue notification observer delivered via `queue: .main`.
        try? await Task.sleep(for: .milliseconds(30))
        #expect(liveBarView.renderedButtonHasRealFavicon(forBookmarkURL: framerURL) == true)
        #expect(liveBarView.renderedButtonPreferredWidth(forBookmarkURL: framerURL) == BookmarksBarView.compactIconOnlyButtonWidth)

        // 5) `BookmarkHistoryStore.updateFaviconURL` updates exact URL + same-host nil-favicon bookmarks, persists 0600,
        //    posts `BookmarkHistoryBroadcast.didChangeNotification`, and no-ops on identical repeat calls.
        let storeBroadcastCounter = LockedCounter()
        let storeBroadcastToken = notifCenter.addObserver(
            forName: BookmarkHistoryBroadcast.didChangeNotification,
            object: nil,
            queue: nil
        ) { _ in
            storeBroadcastCounter.increment()
        }
        defer { notifCenter.removeObserver(storeBroadcastToken) }

        #expect(store.updateFaviconURL("javascript:alert(1)", forPageURL: framerURL, notificationCenter: notifCenter) == false)
        #expect(store.updateFaviconURL(framerIconURL, forPageURL: framerURL, notificationCenter: notifCenter) == true)
        #expect(storeBroadcastCounter.count == 1)

        // Calling again with identical faviconURL must return false without writing or re-broadcasting.
        #expect(store.updateFaviconURL(framerIconURL, forPageURL: framerURL, notificationCenter: notifCenter) == false)
        #expect(storeBroadcastCounter.count == 1)

        // Reload from disk to confirm durable 0600 update on both exact URL and same-host sibling bookmark.
        let reloadedAfterFavicon = BookmarkHistoryStore(dataDirectory: sandbox.dataDir).snapshot()
        let reloadedBlank = try #require(reloadedAfterFavicon.bookmarks.first { $0.url == framerURL })
        let reloadedSibling = try #require(reloadedAfterFavicon.bookmarks.first { $0.url == siblingFramer.url })
        #expect(reloadedBlank.faviconURL == framerIconURL)
        #expect(reloadedBlank.isIconOnly == true)
        #expect(reloadedSibling.faviconURL == framerIconURL)

        // 6) CR-BMUI-2 & CR-BMUI-3 hardening:
        //    - Extended private/local host detection (0.0.0.0, 169.254.*, IPv6 ULA/link-local, IPv4-mapped IPv6).
        //    - Redirect SSRF guard blocks public -> private/metadata/non-http redirects while permitting public HTTPS.
        //    - HTML comment skipping ignores commented-out `<link>` tags.
        //    - `recordResolvedFavicon` memory-cache hit backfills `pageKey`/`hostKey` onto disk for new pages.
        for privateHost in [
            "localhost",
            "localhost.",
            "foo.localhost",
            "0.0.0.0",
            "127.0.0.1",
            "169.254.169.254",
            "10.0.0.5",
            "172.16.1.1",
            "192.168.1.1",
            "100.64.0.1",
            "::",
            "::1",
            "[::1]",
            "fc00::1",
            "fd12:3456:789a::1",
            "fe80::1",
            "::ffff:127.0.0.1",
            "::ffff:7f00:1",
            "::ffff:169.254.169.254",
            "[::ffff:a9fe:a9fe]",
        ] {
            #expect(FaviconCache.isPrivateOrLocalHost(privateHost) == true, "Expected private host: \(privateHost)")
        }
        for publicHost in ["framerusercontent.com", "github.com", "8.8.8.8", "2606:4700:4700::1111"] {
            #expect(FaviconCache.isPrivateOrLocalHost(publicHost) == false, "Expected public host: \(publicHost)")
        }

        let publicOrigin = URL(string: "https://gjellerup.framer.website/zh/")
        #expect(FaviconCache.shouldAllowRedirect(from: publicOrigin, to: URL(string: framerIconURL)) == true)
        for blockedRedirect in [
            "http://127.0.0.1:8080/icon.png",
            "http://0.0.0.0/icon.png",
            "http://169.254.169.254/latest/meta-data/",
            "http://[fd00::1]/icon.png",
            "http://[fe80::1]/icon.png",
            "http://[::ffff:127.0.0.1]/icon.png",
            "file:///etc/passwd",
            "javascript:alert(1)",
        ] {
            #expect(
                FaviconCache.shouldAllowRedirect(from: publicOrigin, to: URL(string: blockedRedirect)) == false,
                "Expected redirect blocked: \(blockedRedirect)"
            )
        }

        let commentedHTML = """
        <html><head>
          <!-- <link rel="apple-touch-icon" href="https://commented.example.com/fake.png"> -->
          <link rel="icon" href="https://real.example.com/actual.png">
        </head></html>
        """
        let extractedIgnoringComments = FaviconCache.extractFaviconURLsFromHTMLHead(
            Data(commentedHTML.utf8),
            baseURL: baseURL
        )
        #expect(extractedIgnoringComments.map(\.absoluteString) == ["https://real.example.com/actual.png"])

        // When `iconURL` is already in memory & disk cache, `recordResolvedFavicon` for a second page URL
        // must backfill `pageKey` and `hostKey` on disk so a cold cache hits offline without `iconURL`.
        let secondPageURL = "https://another-site.example.org/landing"
        let backfilled: Bool = await withCheckedContinuation { continuation in
            probeCache.recordResolvedFavicon(forPageURL: secondPageURL, iconURL: framerIconURL) { img in
                continuation.resume(returning: img != nil)
            }
        }
        #expect(backfilled == true)
        let coldCacheAfterBackfill = FaviconCache(countLimit: 32, diskCacheDirectory: diskCacheDir) { _ in
            Issue.record("Expected offline disk hit for backfilled pageKey/hostKey")
            return Data()
        }
        #expect(coldCacheAfterBackfill.cachedFavicon(forPageURL: secondPageURL) != nil)
    }

    // MARK: - Test Helpers

    private final class LockedCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func increment() {
            lock.lock()
            value += 1
            lock.unlock()
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    @MainActor
    private final class RecordingBookmarksBarDelegate: BookmarksBarViewDelegate {
        var selectedBookmarks: [ImportedBookmark] = []
        var importRequestCount = 0

        func bookmarksBarView(_ view: BookmarksBarView, didSelectBookmark bookmark: ImportedBookmark) {
            selectedBookmarks.append(bookmark)
        }

        func bookmarksBarViewDidRequestImport(_ view: BookmarksBarView) {
            importRequestCount += 1
        }
    }

    // MARK: - Test Fixture Sandbox Builder

    private final class TestSandbox {
        let rootDir: URL
        let homeDir: URL
        let dataDir: URL

        var braveDir: URL {
            homeDir
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
                .appendingPathComponent("BraveSoftware", isDirectory: true)
                .appendingPathComponent("Brave-Browser", isDirectory: true)
        }

        var chromeDir: URL {
            homeDir
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
                .appendingPathComponent("Google", isDirectory: true)
                .appendingPathComponent("Chrome", isDirectory: true)
        }

        var arcBaseDir: URL {
            homeDir
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
                .appendingPathComponent("Arc", isDirectory: true)
        }

        var safariDir: URL {
            homeDir
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Safari", isDirectory: true)
        }

        init() throws {
            let base = FileManager.default.temporaryDirectory
                .appendingPathComponent("prism-migration-tests-\(UUID().uuidString)", isDirectory: true)
            self.rootDir = base
            self.homeDir = base.appendingPathComponent("home", isDirectory: true)
            self.dataDir = base.appendingPathComponent("prism-data", isDirectory: true)
            try FileManager.default.createDirectory(at: homeDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: rootDir)
        }

        func createBraveFixture(
            profileName: String,
            uniqueBookmarkCount: Int,
            sharedBookmarkURL: String?,
            unsafeBookmarkURLs: [String],
            bookmarkDateWebKitMicros: Int64,
            uniqueHistoryCount: Int,
            sharedHistoryURL: String?,
            sharedHistoryVisits: Int,
            sharedHistoryWebKitMicros: Int64,
            unsafeHistoryURLs: [String],
            useWALMode: Bool
        ) throws {
            try createChromiumFixture(
                under: braveDir,
                hostPrefix: "brave",
                profileName: profileName,
                uniqueBookmarkCount: uniqueBookmarkCount,
                sharedBookmarkURL: sharedBookmarkURL,
                unsafeBookmarkURLs: unsafeBookmarkURLs,
                bookmarkDateWebKitMicros: bookmarkDateWebKitMicros,
                uniqueHistoryCount: uniqueHistoryCount,
                sharedHistoryURL: sharedHistoryURL,
                sharedHistoryVisits: sharedHistoryVisits,
                sharedHistoryWebKitMicros: sharedHistoryWebKitMicros,
                unsafeHistoryURLs: unsafeHistoryURLs,
                useWALMode: useWALMode
            )
        }

        func createChromeFixture(
            profileName: String,
            uniqueBookmarkCount: Int,
            sharedBookmarkURL: String?,
            unsafeBookmarkURLs: [String],
            bookmarkDateWebKitMicros: Int64,
            uniqueHistoryCount: Int,
            sharedHistoryURL: String?,
            sharedHistoryVisits: Int,
            sharedHistoryWebKitMicros: Int64,
            unsafeHistoryURLs: [String],
            useWALMode: Bool
        ) throws {
            try createChromiumFixture(
                under: chromeDir,
                hostPrefix: "chrome",
                profileName: profileName,
                uniqueBookmarkCount: uniqueBookmarkCount,
                sharedBookmarkURL: sharedBookmarkURL,
                unsafeBookmarkURLs: unsafeBookmarkURLs,
                bookmarkDateWebKitMicros: bookmarkDateWebKitMicros,
                uniqueHistoryCount: uniqueHistoryCount,
                sharedHistoryURL: sharedHistoryURL,
                sharedHistoryVisits: sharedHistoryVisits,
                sharedHistoryWebKitMicros: sharedHistoryWebKitMicros,
                unsafeHistoryURLs: unsafeHistoryURLs,
                useWALMode: useWALMode
            )
        }

        private func createChromiumFixture(
            under rootDir: URL,
            hostPrefix: String,
            profileName: String,
            uniqueBookmarkCount: Int,
            sharedBookmarkURL: String?,
            unsafeBookmarkURLs: [String],
            bookmarkDateWebKitMicros: Int64,
            uniqueHistoryCount: Int,
            sharedHistoryURL: String?,
            sharedHistoryVisits: Int,
            sharedHistoryWebKitMicros: Int64,
            unsafeHistoryURLs: [String],
            useWALMode: Bool
        ) throws {
            let profileDir = rootDir.appendingPathComponent(profileName, isDirectory: true)
            try FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)

            // Build realistic Chromium Bookmarks JSON across bookmark_bar (nested), other, and synced.
            var rustChildren: [[String: Any]] = []
            var otherChildren: [[String: Any]] = []
            var syncedChildren: [[String: Any]] = []

            if let sharedBookmarkURL {
                rustChildren.append([
                    "type": "url",
                    "name": "The Swift Programming Language",
                    "url": sharedBookmarkURL,
                    "date_added": String(bookmarkDateWebKitMicros),
                ])
            }
            for (idx, unsafeURL) in unsafeBookmarkURLs.enumerated() {
                otherChildren.append([
                    "type": "url",
                    "name": "Unsafe \(idx)",
                    "url": unsafeURL,
                    "date_added": String(bookmarkDateWebKitMicros),
                ])
            }

            let sanitizedProfileSlug = profileName
                .lowercased()
                .replacingOccurrences(of: " ", with: "-")
            let bookmarkPathPrefix = (hostPrefix == "chrome") ? "bookmark" : "\(sanitizedProfileSlug)-bookmark"
            let historyPathPrefix = (hostPrefix == "chrome") ? "page" : "\(sanitizedProfileSlug)-page"

            for i in 0..<uniqueBookmarkCount {
                let item: [String: Any] = [
                    "type": "url",
                    "name": "\(hostPrefix.capitalized) Bookmark \(i)",
                    "url": "https://\(hostPrefix).example.com/\(bookmarkPathPrefix)/\(i)",
                    "date_added": String(bookmarkDateWebKitMicros),
                ]
                if i % 3 == 0 {
                    rustChildren.append(item)
                } else if i % 3 == 1 {
                    otherChildren.append(item)
                } else {
                    syncedChildren.append(item)
                }
            }

            let bookmarksJSON: [String: Any] = [
                "version": 1,
                "roots": [
                    "bookmark_bar": [
                        "type": "folder",
                        "name": "Bookmarks Bar",
                        "children": [
                            [
                                "type": "folder",
                                "name": "Engineering",
                                "children": [
                                    [
                                        "type": "folder",
                                        "name": "Rust",
                                        "children": rustChildren,
                                    ]
                                ],
                            ]
                        ],
                    ],
                    "other": [
                        "type": "folder",
                        "name": "Other Bookmarks",
                        "children": otherChildren,
                    ],
                    "synced": [
                        "type": "folder",
                        "name": "Synced Bookmarks",
                        "children": syncedChildren,
                    ],
                ],
            ]

            let bookmarksData = try JSONSerialization.data(withJSONObject: bookmarksJSON, options: [])
            try bookmarksData.write(to: profileDir.appendingPathComponent("Bookmarks"))

            // Build real SQLite `History` database.
            var sqlLines: [String] = []
            sqlLines.reserveCapacity(uniqueHistoryCount + 32)
            if useWALMode {
                sqlLines.append("PRAGMA journal_mode=WAL;")
                sqlLines.append("PRAGMA wal_autocheckpoint=0;")
            }
            sqlLines.append("BEGIN TRANSACTION;")
            sqlLines.append(
                "CREATE TABLE urls (id INTEGER PRIMARY KEY, url TEXT NOT NULL, title TEXT, visit_count INTEGER NOT NULL, last_visit_time INTEGER NOT NULL);"
            )

            var nextID = 1
            if let sharedHistoryURL {
                sqlLines.append(
                    "INSERT INTO urls (id, url, title, visit_count, last_visit_time) VALUES (\(nextID), '\(Self.sqlEscape(sharedHistoryURL))', 'Hacker News', \(sharedHistoryVisits), \(sharedHistoryWebKitMicros));"
                )
                nextID += 1
            }
            for (idx, unsafeURL) in unsafeHistoryURLs.enumerated() {
                sqlLines.append(
                    "INSERT INTO urls (id, url, title, visit_count, last_visit_time) VALUES (\(nextID), '\(Self.sqlEscape(unsafeURL))', 'Unsafe History \(idx)', 1, \(sharedHistoryWebKitMicros));"
                )
                nextID += 1
            }
            for i in 0..<uniqueHistoryCount {
                let ts = sharedHistoryWebKitMicros + Int64(i) * 1_000_000
                sqlLines.append(
                    "INSERT INTO urls (id, url, title, visit_count, last_visit_time) VALUES (\(nextID), 'https://\(hostPrefix)-history.example.com/\(historyPathPrefix)/\(i)', '\(hostPrefix.capitalized) Page \(i)', \((i % 4) + 1), \(ts));"
                )
                nextID += 1
            }
            sqlLines.append("COMMIT;")

            try Self.executeSQLite(
                databaseURL: profileDir.appendingPathComponent("History"),
                sql: sqlLines.joined(separator: "\n")
            )
        }

        func createArcFixture(
            profileName: String,
            sidebarUniqueBookmarkCount: Int,
            chromiumUniqueBookmarkCount: Int,
            sharedBookmarkURL: String?,
            unsafeBookmarkURLs: [String],
            arcCoreDataSeconds: Double,
            chromeWebKitMicros: Int64,
            uniqueHistoryCount: Int,
            sharedHistoryURL: String?,
            sharedHistoryVisits: Int,
            sharedHistoryWebKitMicros: Int64,
            unsafeHistoryURLs: [String]
        ) throws {
            let profileDir = arcBaseDir
                .appendingPathComponent("User Data", isDirectory: true)
                .appendingPathComponent(profileName, isDirectory: true)
            try FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)

            // 1) Arc Chromium Bookmarks JSON
            var barChildren: [[String: Any]] = []
            for i in 0..<chromiumUniqueBookmarkCount {
                barChildren.append([
                    "type": "url",
                    "name": "Arc Chromium Bookmark \(i)",
                    "url": "https://arc-chromium.example.com/bookmark/\(i)",
                    "date_added": String(chromeWebKitMicros),
                ])
            }
            let bookmarksJSON: [String: Any] = [
                "version": 1,
                "roots": [
                    "bookmark_bar": [
                        "type": "folder",
                        "name": "Bookmarks Bar",
                        "children": barChildren,
                    ]
                ],
            ]
            let bookmarksData = try JSONSerialization.data(withJSONObject: bookmarksJSON, options: [])
            try bookmarksData.write(to: profileDir.appendingPathComponent("Bookmarks"))

            // 2) Authentic Arc StorableSidebar.json with alternating `[id, object]` arrays for spaces & items.
            let topAppsContainerID = "top-apps-container-1"
            let spaceID = "space-work-1"
            let pinnedContainerID = "pinned-container-work-1"
            let unpinnedContainerID = "unpinned-container-work-1"
            let aiDocsFolderID = "folder-ai-docs-1"

            var itemsArray: [Any] = [
                topAppsContainerID,
                [
                    "id": topAppsContainerID,
                    "data": [
                        "itemContainer": [
                            "containerType": [
                                "topApps": [:]
                            ]
                        ]
                    ],
                ],
                aiDocsFolderID,
                [
                    "id": aiDocsFolderID,
                    "parentID": pinnedContainerID,
                    "title": "AI Docs",
                    "data": [
                        "list": [:]
                    ],
                ],
            ]

            if let sharedBookmarkURL {
                let sharedID = "arc-shared-bookmark"
                itemsArray.append(sharedID)
                itemsArray.append([
                    "id": sharedID,
                    "parentID": aiDocsFolderID,
                    "title": "Swift Book (Arc Duplicate)",
                    "createdAt": arcCoreDataSeconds,
                    "data": [
                        "tab": [
                            "savedURL": sharedBookmarkURL,
                            "savedTitle": "Swift Book",
                        ]
                    ],
                ])
            }

            for (idx, unsafeURL) in unsafeBookmarkURLs.enumerated() {
                let unsafeID = "arc-unsafe-\(idx)"
                itemsArray.append(unsafeID)
                itemsArray.append([
                    "id": unsafeID,
                    "parentID": pinnedContainerID,
                    "title": "Arc Unsafe \(idx)",
                    "createdAt": arcCoreDataSeconds,
                    "data": [
                        "tab": [
                            "savedURL": unsafeURL,
                            "savedTitle": "Arc Unsafe \(idx)",
                        ]
                    ],
                ])
            }

            for i in 0..<sidebarUniqueBookmarkCount {
                let itemID = "arc-sidebar-item-\(i)"
                let parentID: String
                let urlString: String
                if i % 3 == 0 {
                    parentID = topAppsContainerID
                    urlString = "https://arc-sidebar.example.com/top-app/\(i)"
                } else if i % 3 == 1 {
                    parentID = aiDocsFolderID
                    urlString = "https://arc-sidebar.example.com/pinned/\(i)"
                } else {
                    parentID = unpinnedContainerID
                    urlString = "https://arc-sidebar.example.com/space/\(i)"
                }
                itemsArray.append(itemID)
                itemsArray.append([
                    "id": itemID,
                    "parentID": parentID,
                    "title": "Arc Item \(i)",
                    "createdAt": arcCoreDataSeconds,
                    "data": [
                        "tab": [
                            "savedURL": urlString,
                            "savedTitle": "Arc Saved Title \(i)",
                        ]
                    ],
                ])
            }

            let sidebarJSON: [String: Any] = [
                "version": 1,
                "sidebar": [
                    "containers": [
                        ["global": [:]],
                        [
                            "topAppsContainerIDs": ["default", topAppsContainerID],
                            "spaces": [
                                spaceID,
                                [
                                    "id": spaceID,
                                    "title": "Work Space",
                                    "containerIDs": [
                                        "pinned",
                                        pinnedContainerID,
                                        "unpinned",
                                        unpinnedContainerID,
                                    ],
                                ],
                            ],
                            "items": itemsArray,
                        ],
                    ]
                ],
            ]

            let sidebarData = try JSONSerialization.data(withJSONObject: sidebarJSON, options: [])
            try sidebarData.write(to: arcBaseDir.appendingPathComponent("StorableSidebar.json"))

            // 3) Arc Chromium History SQLite DB
            var sqlLines: [String] = [
                "BEGIN TRANSACTION;",
                "CREATE TABLE urls (id INTEGER PRIMARY KEY, url TEXT NOT NULL, title TEXT, visit_count INTEGER NOT NULL, last_visit_time INTEGER NOT NULL);",
            ]
            var nextID = 1
            if let sharedHistoryURL {
                sqlLines.append(
                    "INSERT INTO urls (id, url, title, visit_count, last_visit_time) VALUES (\(nextID), '\(Self.sqlEscape(sharedHistoryURL))', 'Hacker News (Arc)', \(sharedHistoryVisits), \(sharedHistoryWebKitMicros));"
                )
                nextID += 1
            }
            for (idx, unsafeURL) in unsafeHistoryURLs.enumerated() {
                sqlLines.append(
                    "INSERT INTO urls (id, url, title, visit_count, last_visit_time) VALUES (\(nextID), '\(Self.sqlEscape(unsafeURL))', 'Arc Unsafe \(idx)', 1, \(sharedHistoryWebKitMicros));"
                )
                nextID += 1
            }
            for i in 0..<uniqueHistoryCount {
                let ts = sharedHistoryWebKitMicros + Int64(i) * 1_000_000
                sqlLines.append(
                    "INSERT INTO urls (id, url, title, visit_count, last_visit_time) VALUES (\(nextID), 'https://arc-history.example.com/page/\(i)', 'Arc Page \(i)', \((i % 3) + 1), \(ts));"
                )
                nextID += 1
            }
            sqlLines.append("COMMIT;")

            try Self.executeSQLite(
                databaseURL: profileDir.appendingPathComponent("History"),
                sql: sqlLines.joined(separator: "\n")
            )
        }

        func createSafariFixture(
            uniqueBookmarkCount: Int,
            sharedBookmarkURL: String?,
            unsafeBookmarkURLs: [String],
            bookmarkDate: Date,
            uniqueHistoryCount: Int,
            sharedHistoryURL: String?,
            sharedHistoryVisits: Int,
            sharedHistoryCoreDataSeconds: Double,
            unsafeHistoryURLs: [String],
            plistFormat: PropertyListSerialization.PropertyListFormat
        ) throws {
            try FileManager.default.createDirectory(at: safariDir, withIntermediateDirectories: true)

            // 1) Binary (or XML) Safari Bookmarks.plist
            var macOSChildren: [[String: Any]] = []
            if let sharedBookmarkURL {
                macOSChildren.append([
                    "WebBookmarkType": "WebBookmarkTypeLeaf",
                    "URLString": sharedBookmarkURL,
                    "URIDictionary": ["title": "Swift Book (Safari Duplicate)"],
                    "ReadingList": ["DateAdded": bookmarkDate],
                ])
            }
            for (idx, unsafeURL) in unsafeBookmarkURLs.enumerated() {
                macOSChildren.append([
                    "WebBookmarkType": "WebBookmarkTypeLeaf",
                    "URLString": unsafeURL,
                    "URIDictionary": ["title": "Safari Unsafe \(idx)"],
                ])
            }
            for i in 0..<uniqueBookmarkCount {
                macOSChildren.append([
                    "WebBookmarkType": "WebBookmarkTypeLeaf",
                    "URLString": "https://safari.example.com/bookmark/\(i)",
                    "URIDictionary": ["title": "Safari Bookmark \(i)"],
                    "ReadingList": ["DateAdded": bookmarkDate],
                ])
            }

            let plistRoot: [String: Any] = [
                "WebBookmarkType": "WebBookmarkTypeList",
                "Children": [
                    [
                        "WebBookmarkType": "WebBookmarkTypeList",
                        "Title": "BookmarksBar",
                        "Children": [
                            [
                                "WebBookmarkType": "WebBookmarkTypeList",
                                "Title": "Reading",
                                "Children": [
                                    [
                                        "WebBookmarkType": "WebBookmarkTypeList",
                                        "Title": "macOS",
                                        "Children": macOSChildren,
                                    ]
                                ],
                            ]
                        ],
                    ]
                ],
            ]

            let plistData = try PropertyListSerialization.data(
                fromPropertyList: plistRoot,
                format: plistFormat,
                options: 0
            )
            try plistData.write(to: safariDir.appendingPathComponent("Bookmarks.plist"))

            // 2) Real Safari History.db (`history_items` + `history_visits` with CoreData 2001 epoch timestamps)
            var sqlLines: [String] = [
                "BEGIN TRANSACTION;",
                "CREATE TABLE history_items (id INTEGER PRIMARY KEY, url TEXT NOT NULL, visit_count INTEGER NOT NULL);",
                "CREATE TABLE history_visits (id INTEGER PRIMARY KEY, history_item INTEGER NOT NULL, visit_time REAL NOT NULL, title TEXT);",
                "CREATE INDEX idx_history_visits_item ON history_visits(history_item);",
            ]

            var itemID = 1
            var visitID = 1
            if let sharedHistoryURL {
                sqlLines.append(
                    "INSERT INTO history_items (id, url, visit_count) VALUES (\(itemID), '\(Self.sqlEscape(sharedHistoryURL))', \(sharedHistoryVisits));"
                )
                sqlLines.append(
                    "INSERT INTO history_visits (id, history_item, visit_time, title) VALUES (\(visitID), \(itemID), \(sharedHistoryCoreDataSeconds), 'Hacker News (Safari Latest)');"
                )
                itemID += 1
                visitID += 1
            }
            for (idx, unsafeURL) in unsafeHistoryURLs.enumerated() {
                sqlLines.append(
                    "INSERT INTO history_items (id, url, visit_count) VALUES (\(itemID), '\(Self.sqlEscape(unsafeURL))', 1);"
                )
                sqlLines.append(
                    "INSERT INTO history_visits (id, history_item, visit_time, title) VALUES (\(visitID), \(itemID), \(sharedHistoryCoreDataSeconds), 'Safari Unsafe \(idx)');"
                )
                itemID += 1
                visitID += 1
            }
            for i in 0..<uniqueHistoryCount {
                let ts = sharedHistoryCoreDataSeconds - Double(i + 1) * 10.0
                sqlLines.append(
                    "INSERT INTO history_items (id, url, visit_count) VALUES (\(itemID), 'https://safari-history.example.com/article/\(i)', \((i % 5) + 1));"
                )
                sqlLines.append(
                    "INSERT INTO history_visits (id, history_item, visit_time, title) VALUES (\(visitID), \(itemID), \(ts), 'Safari Article \(i)');"
                )
                itemID += 1
                visitID += 1
            }
            sqlLines.append("COMMIT;")

            try Self.executeSQLite(
                databaseURL: safariDir.appendingPathComponent("History.db"),
                sql: sqlLines.joined(separator: "\n")
            )
        }

        static func executeSQLite(databaseURL: URL, sql: String) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
            process.arguments = [databaseURL.path]

            let stdinPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardInput = stdinPipe
            process.standardOutput = FileHandle.nullDevice
            process.standardError = stderrPipe

            try process.run()
            if let sqlData = sql.data(using: .utf8) {
                try stdinPipe.fileHandleForWriting.write(contentsOf: sqlData)
            }
            try stdinPipe.fileHandleForWriting.close()
            try stderrPipe.fileHandleForWriting.close()

            let errData = (try? stderrPipe.fileHandleForReading.readToEnd()) ?? Data()
            process.waitUntilExit()
            try? stderrPipe.fileHandleForReading.close()

            if process.terminationStatus != 0 {
                let errMsg = String(decoding: errData, as: UTF8.self)
                throw BrowserMigrationError.sqliteQueryFailed(
                    browser: .chrome,
                    path: databaseURL.path,
                    exitCode: process.terminationStatus,
                    stderr: errMsg
                )
            }
        }

        private static func sqlEscape(_ raw: String) -> String {
            raw.replacingOccurrences(of: "'", with: "''")
        }

        static func makeValidPNGData() throws -> Data {
            let rep = try #require(
                NSBitmapImageRep(
                    bitmapDataPlanes: nil,
                    pixelsWide: 16,
                    pixelsHigh: 16,
                    bitsPerSample: 8,
                    samplesPerPixel: 4,
                    hasAlpha: true,
                    isPlanar: false,
                    colorSpaceName: .deviceRGB,
                    bytesPerRow: 0,
                    bitsPerPixel: 0
                )
            )
            for y in 0..<16 {
                for x in 0..<16 {
                    rep.setColor(.systemBlue, atX: x, y: y)
                }
            }
            return try #require(rep.representation(using: .png, properties: [:]))
        }
    }
}
