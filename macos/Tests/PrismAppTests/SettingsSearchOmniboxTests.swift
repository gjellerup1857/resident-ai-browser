import Foundation
import PrismAppCore
import PrismCoreService
import Testing

@Suite("SET-06 Search Engines, Custom Keyword Shortcuts & Local Omnibox Suggestions Applier Tests")
@MainActor
struct SettingsSearchOmniboxTests {
    // MARK: - 1. Toggle Off Strictly Returns Empty Suggestions

    @Test("When showOmniboxSuggestions is disabled (or toggled off via notification), suggestions strictly returns []")
    func disabledOmniboxSuggestionsStrictlyReturnsEmpty() {
        let suiteName = "com.projectprism.tests.set06.toggle.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let applier = SearchAndOmniboxApplier(
            preferencesStore: defaults,
            notificationCenter: center
        )

        let tabID = UUID()
        let bookmarks = [
            ImportedBookmark(
                url: "https://swift.org/documentation",
                title: "Swift Documentation",
                folderPath: ["Dev"],
                sourceBrowser: .brave,
                dateAdded: Date()
            )
        ]
        let history = [
            ImportedHistoryEntry(
                url: "https://developer.apple.com/swift",
                title: "Swift - Apple Developer",
                visitCount: 42,
                lastVisitedAt: Date(),
                sourceBrowser: .chrome
            )
        ]
        let openTabs = [(id: tabID, title: "Swift Evolution", url: "https://swift.org/swift-evolution")]

        // Enabled by default: produces ranked local suggestions.
        #expect(applier.showOmniboxSuggestions == true)
        let enabledSuggestions = applier.suggestions(
            for: "swift",
            bookmarks: bookmarks,
            history: history,
            openTabs: openTabs,
            isIncognito: false
        )
        #expect(!enabledSuggestions.isEmpty)

        // Toggle off via BraveAppearanceBroadcast notification -> immediate sync & empty results.
        var callbackValues: [Bool] = []
        applier.onShowOmniboxSuggestionsChanged = { callbackValues.append($0) }

        BraveAppearanceBroadcast.postShowOmniboxSuggestionsChanged(false, center: center)
        #expect(applier.showOmniboxSuggestions == false)
        #expect(callbackValues == [false])

        let disabledNormal = applier.suggestions(
            for: "swift",
            bookmarks: bookmarks,
            history: history,
            openTabs: openTabs,
            isIncognito: false
        )
        let disabledIncognito = applier.suggestions(
            for: "swift",
            bookmarks: bookmarks,
            history: history,
            openTabs: openTabs,
            isIncognito: true
        )
        #expect(disabledNormal.isEmpty)
        #expect(disabledIncognito.isEmpty)

        // Re-enable via notification -> suggestions immediately resume.
        BraveAppearanceBroadcast.postShowOmniboxSuggestionsChanged(true, center: center)
        #expect(applier.showOmniboxSuggestions == true)
        #expect(callbackValues == [false, true])
        #expect(
            !applier.suggestions(
                for: "swift",
                bookmarks: bookmarks,
                history: history,
                openTabs: openTabs,
                isIncognito: false
            ).isEmpty
        )
    }

    // MARK: - 2. All 8 ExtendedSearchEngine Normal / Private Window Isolation

    @Test("All 8 ExtendedSearchEngine choices strictly separate normal and private windows and react live to broadcasts")
    func eightSearchEnginesSeparateNormalAndPrivateWindows() {
        let suiteName = "com.projectprism.tests.set06.engines.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let applier = SearchAndOmniboxApplier(
            preferencesStore: defaults,
            notificationCenter: center
        )

        // Verify defaults: normal = .google, private = .duckDuckGo
        #expect(applier.selectedSearchEngine == .google)
        #expect(applier.selectedPrivateSearchEngine == .duckDuckGo)

        let expectedHosts: [ExtendedSearchEngine: String] = [
            .google: "www.google.com",
            .duckDuckGo: "duckduckgo.com",
            .braveSearch: "search.brave.com",
            .bing: "www.bing.com",
            .yahoo: "search.yahoo.com",
            .ecosia: "www.ecosia.org",
            .kagi: "kagi.com",
            .startpage: "www.startpage.com",
        ]
        #expect(ExtendedSearchEngine.allCases.count == 8)

        var recordedPairs: [(ExtendedSearchEngine, ExtendedSearchEngine)] = []
        applier.onSearchEnginesChanged = { normal, privateEngine in
            recordedPairs.append((normal, privateEngine))
        }

        let allEngines = ExtendedSearchEngine.allCases
        for (index, normalEngine) in allEngines.enumerated() {
            let privateEngine = allEngines[(index + 3) % allEngines.count]
            BrowserPreferencesBroadcast.postSearchEnginesChanged(
                defaultEngine: normalEngine,
                privateEngine: privateEngine,
                center: center
            )

            #expect(applier.selectedSearchEngine == normalEngine)
            #expect(applier.selectedPrivateSearchEngine == privateEngine)

            let normalURL = applier.resolveNavigationInput("Project Prism 瀏覽器", isIncognito: false)
            let privateURL = applier.resolveNavigationInput("Project Prism 瀏覽器", isIncognito: true)

            #expect(normalURL == normalEngine.searchURL(for: "Project Prism 瀏覽器"))
            #expect(privateURL == privateEngine.searchURL(for: "Project Prism 瀏覽器"))
            #expect(URL(string: normalURL)?.host == expectedHosts[normalEngine])
            #expect(URL(string: privateURL)?.host == expectedHosts[privateEngine])
            #expect(normalURL != privateURL)
        }

        #expect(recordedPairs.count == allEngines.count)
    }

    // MARK: - 3. Custom Keyword Shortcuts, Strict %s Encoding & Unsafe Template Rejection

    @Test("Custom search engine keyword applies strict RFC 3986 %s encoding and rejects non-http(s) or malformed templates")
    func customKeywordShortcutEncodingAndTemplateValidation() {
        let suiteName = "com.projectprism.tests.set06.custom.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let applier = SearchAndOmniboxApplier(
            preferencesStore: defaults,
            notificationCenter: center
        )

        let githubShortcut = CustomSearchEngineEntry(
            name: "GitHub",
            keyword: "GH",
            urlTemplate: "https://github.com/search?q=%s&type=repositories"
        )
        #expect(githubShortcut.keyword == "gh")
        #expect(githubShortcut.isValid == true)
        #expect(applier.upsertCustomSearchEngine(githubShortcut) == true)

        // Case-insensitive keyword matching + strict RFC 3986 encoding of &, =, #, +, spaces, and CJK.
        let resolvedComplex = applier.resolveNavigationInput(
            "Gh swift&rust=fast #1 +測試",
            isIncognito: false
        )
        let expectedEncoded = CustomSearchEngineEntry.percentEncodeQueryValue("swift&rust=fast #1 +測試")
        #expect(expectedEncoded.contains("%26"))
        #expect(expectedEncoded.contains("%3D"))
        #expect(expectedEncoded.contains("%23"))
        #expect(expectedEncoded.contains("%2B"))
        #expect(expectedEncoded.contains("%20"))
        #expect(!expectedEncoded.contains("&"))
        #expect(!expectedEncoded.contains(" "))
        #expect(resolvedComplex == "https://github.com/search?q=\(expectedEncoded)&type=repositories")

        // Works consistently in incognito mode as well.
        let resolvedIncognito = applier.resolveNavigationInput("gh swift 6", isIncognito: true)
        #expect(resolvedIncognito == "https://github.com/search?q=swift%206&type=repositories")

        // Bare keyword without query falls back to default search engine (never submits empty %s).
        let bareKeyword = applier.resolveNavigationInput("gh", isIncognito: false)
        #expect(bareKeyword == ExtendedSearchEngine.google.searchURL(for: "gh"))

        // Reject dangerous / invalid templates strictly.
        let invalidEntries: [CustomSearchEngineEntry] = [
            CustomSearchEngineEntry(name: "JS", keyword: "js", urlTemplate: "javascript:alert('%s')"),
            CustomSearchEngineEntry(name: "Data", keyword: "dt", urlTemplate: "data:text/html,%s"),
            CustomSearchEngineEntry(name: "File", keyword: "fl", urlTemplate: "file:///etc/%s"),
            CustomSearchEngineEntry(name: "FTP", keyword: "ftp", urlTemplate: "ftp://example.com/?q=%s"),
            CustomSearchEngineEntry(name: "NoPlaceholder", keyword: "np", urlTemplate: "https://example.com/search"),
            CustomSearchEngineEntry(name: "HostInjection", keyword: "hi", urlTemplate: "https://%s.evil.com/search"),
            CustomSearchEngineEntry(name: "SchemeInjection", keyword: "si", urlTemplate: "%s://example.com/search"),
            CustomSearchEngineEntry(name: "UserInfo", keyword: "ui", urlTemplate: "https://user:pass@example.com/?q=%s"),
            CustomSearchEngineEntry(name: "BlankKeyword", keyword: "   ", urlTemplate: "https://example.com/?q=%s"),
            CustomSearchEngineEntry(name: "SpaceKeyword", keyword: "my key", urlTemplate: "https://example.com/?q=%s"),
        ]

        for entry in invalidEntries {
            #expect(entry.isValid == false)
            #expect(entry.searchURL(for: "test") == nil)
            #expect(applier.upsertCustomSearchEngine(entry) == false)
        }

        // Unsafe keyword input falls back to safe default search engine, never emitting dangerous schemes.
        let fallbackJS = applier.resolveNavigationInput("js alert(1)", isIncognito: false)
        #expect(fallbackJS == ExtendedSearchEngine.google.searchURL(for: "js alert(1)"))
        #expect(!fallbackJS.lowercased().hasPrefix("javascript:"))
    }

    // MARK: - 4. Ranking Order, Bilingual Matching, Zero-AI & Non-HTTP(S) Filtering, Incognito History Isolation

    @Test("Suggestions enforce tier priority, bilingual case-insensitive matching, Zero-AI/scheme filtering, and zero history leak in incognito")
    func rankingBilingualZeroAiAndIncognitoHistoryIsolation() {
        let suiteName = "com.projectprism.tests.set06.ranking.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let applier = SearchAndOmniboxApplier(
            preferencesStore: defaults,
            notificationCenter: center
        )
        applier.setSearchEngines(normal: .braveSearch, privateEngine: .kagi)

        let tabID = UUID()
        let openTabs: [(id: UUID, title: String, url: String)] = [
            (id: tabID, title: "台灣氣象開放平台 Prism", url: "https://opendata.cwa.gov.tw/prism"),
            (id: UUID(), title: "Chase Online Banking Prism", url: "https://secure.chase.com/prism"),
            (id: UUID(), title: "Prism Settings", url: "prism://settings/search"),
            (id: UUID(), title: "Local File Prism", url: "file:///Users/test/prism.html"),
        ]

        let bookmarks: [ImportedBookmark] = [
            ImportedBookmark(
                url: "https://docs.prism-browser.org/guide",
                title: "Prism 開發指南",
                folderPath: ["Tech"],
                sourceBrowser: .brave,
                dateAdded: Date()
            ),
            // Sensitive Zero-AI bookmark MUST be filtered out.
            ImportedBookmark(
                url: "https://vault.bitwarden.com/#/prism",
                title: "Prism Bitwarden Vault",
                folderPath: ["Vault"],
                sourceBrowser: .chrome,
                dateAdded: Date()
            ),
            // Non-http(s) bookmark MUST be filtered out.
            ImportedBookmark(
                url: "javascript:void('prism')",
                title: "Prism Bookmarklet",
                folderPath: [],
                sourceBrowser: .safari,
                dateAdded: Date()
            ),
        ]

        let history: [ImportedHistoryEntry] = [
            ImportedHistoryEntry(
                url: "https://news.ycombinator.com/item?id=100",
                title: "Prism Low Frequency Discussion",
                visitCount: 2,
                lastVisitedAt: Date().addingTimeInterval(-3600),
                sourceBrowser: .chrome
            ),
            ImportedHistoryEntry(
                url: "https://engineering.example.org/prism-architecture",
                title: "Prism High Frequency Architecture Notes",
                visitCount: 150,
                lastVisitedAt: Date().addingTimeInterval(-600),
                sourceBrowser: .brave
            ),
            // Sensitive Zero-AI history entry MUST never leak.
            ImportedHistoryEntry(
                url: "https://www.esunbank.com.tw/prism-account",
                title: "Prism 玉山銀行網銀",
                visitCount: 999,
                lastVisitedAt: Date(),
                sourceBrowser: .chrome
            ),
        ]

        // Normal window: Open Tab > Bookmark > High-Frequency History > Low-Frequency History > Brave Search
        let normalResults = applier.suggestions(
            for: "PRISM",
            bookmarks: bookmarks,
            history: history,
            openTabs: openTabs,
            isIncognito: false,
            limit: 6
        )

        #expect(normalResults.count == 5)
        #expect(normalResults[0].kind == .openTab)
        #expect(normalResults[0].tabID == tabID)
        #expect(normalResults[0].url == "https://opendata.cwa.gov.tw/prism")

        #expect(normalResults[1].kind == .bookmark)
        #expect(normalResults[1].url == "https://docs.prism-browser.org/guide")

        #expect(normalResults[2].kind == .history)
        #expect(normalResults[2].url == "https://engineering.example.org/prism-architecture")

        #expect(normalResults[3].kind == .history)
        #expect(normalResults[3].url == "https://news.ycombinator.com/item?id=100")

        #expect(normalResults[4].kind == .search)
        #expect(normalResults[4].url == ExtendedSearchEngine.braveSearch.searchURL(for: "PRISM"))

        // Strict zero-leak check: Zero-AI & non-http(s) URLs must never appear.
        for item in normalResults {
            #expect(!item.url.contains("chase.com"))
            #expect(!item.url.contains("bitwarden.com"))
            #expect(!item.url.contains("esunbank.com.tw"))
            #expect(!item.url.hasPrefix("prism://"))
            #expect(!item.url.hasPrefix("file://"))
            #expect(!item.url.hasPrefix("javascript:"))
        }

        // Strict monotonic descending score ordering.
        for idx in 1..<normalResults.count {
            #expect(normalResults[idx - 1].score > normalResults[idx].score)
        }

        // Bilingual CJK matching check.
        let cjkResults = applier.suggestions(
            for: "開發指南",
            bookmarks: bookmarks,
            history: history,
            openTabs: openTabs,
            isIncognito: false
        )
        #expect(cjkResults.first?.kind == .bookmark)
        #expect(cjkResults.first?.url == "https://docs.prism-browser.org/guide")

        // Incognito window: MUST NOT leak ANY normal browsing history, and search uses private engine (.kagi).
        let incognitoResults = applier.suggestions(
            for: "prism",
            bookmarks: bookmarks,
            history: history,
            openTabs: openTabs,
            isIncognito: true,
            limit: 6
        )
        #expect(incognitoResults.allSatisfy { $0.kind != .history })
        #expect(incognitoResults.count == 3)
        #expect(incognitoResults[0].kind == .openTab)
        #expect(incognitoResults[1].kind == .bookmark)
        #expect(incognitoResults[2].kind == .search)
        #expect(incognitoResults[2].url == ExtendedSearchEngine.kagi.searchURL(for: "prism"))
    }

    // MARK: - 5. RAII Observer Deallocation Safety

    @Test("Notification observers detach cleanly on deinit without leaking or crashing")
    func observerBoxDeallocatesCleanly() {
        let center = NotificationCenter()
        weak var weakApplier: SearchAndOmniboxApplier?

        do {
            let scoped = SearchAndOmniboxApplier(
                preferencesStore: nil,
                notificationCenter: center
            )
            weakApplier = scoped
            #expect(weakApplier != nil)
        }

        #expect(weakApplier == nil)

        // Posting notifications after deallocation must be a safe no-op.
        BraveAppearanceBroadcast.postShowOmniboxSuggestionsChanged(false, center: center)
        BrowserPreferencesBroadcast.postSearchEnginesChanged(
            defaultEngine: .kagi,
            privateEngine: .startpage,
            center: center
        )
    }

    // MARK: - 6. URL Deduplication, Limit Clamping, Persistence & BookmarkHistoryStore Overload

    @Test("Deduplicates identical URLs across tiers favoring openTab, respects limit, persists custom engines, and isolates BookmarkHistoryStore history in incognito")
    func deduplicationLimitPersistenceAndStoreOverload() throws {
        let suiteName = "com.projectprism.tests.set06.dedup.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let applier = SearchAndOmniboxApplier(
            preferencesStore: defaults,
            notificationCenter: center
        )

        // Persist a valid custom engine and verify reload into a fresh applier instance.
        let mdn = CustomSearchEngineEntry(
            name: "MDN",
            keyword: "mdn",
            urlTemplate: "https://developer.mozilla.org/en-US/search?q=%s"
        )
        #expect(applier.upsertCustomSearchEngine(mdn) == true)

        let reloaded = SearchAndOmniboxApplier(
            preferencesStore: defaults,
            notificationCenter: center
        )
        #expect(reloaded.customSearchEngines.count == 1)
        #expect(reloaded.resolveNavigationInput("mdn flex grid", isIncognito: false)
            == "https://developer.mozilla.org/en-US/search?q=flex%20grid")

        // Empty/whitespace query and zero limit always return empty.
        #expect(reloaded.suggestions(for: "   ", bookmarks: [], history: [], openTabs: [], isIncognito: false).isEmpty)
        #expect(reloaded.suggestions(for: "swift", bookmarks: [], history: [], openTabs: [], isIncognito: false, limit: 0).isEmpty)

        // Same canonical URL in openTabs, bookmarks, and history -> deduplicated to openTab.
        let store = BookmarkHistoryStore(storageURL: nil)
        try store.merge(
            bookmarks: [
                ImportedBookmark(
                    url: "https://swift.org/",
                    title: "Swift Bookmark",
                    folderPath: [],
                    sourceBrowser: .brave,
                    dateAdded: Date()
                ),
                ImportedBookmark(
                    url: "https://swift.org/blog",
                    title: "Swift Blog",
                    folderPath: [],
                    sourceBrowser: .brave,
                    dateAdded: Date()
                ),
            ],
            history: [
                ImportedHistoryEntry(
                    url: "https://swift.org",
                    title: "Swift History",
                    visitCount: 88,
                    lastVisitedAt: Date(),
                    sourceBrowser: .chrome
                ),
                ImportedHistoryEntry(
                    url: "https://forums.swift.org/t/concurrency",
                    title: "Swift Forums Concurrency",
                    visitCount: 30,
                    lastVisitedAt: Date(),
                    sourceBrowser: .chrome
                ),
            ]
        )

        let tabID = UUID()
        let openTabs = [(id: tabID, title: "Swift Open Tab", url: "https://swift.org")]

        let normalFromStore = reloaded.suggestions(
            for: "swift",
            store: store,
            openTabs: openTabs,
            isIncognito: false,
            limit: 3
        )
        #expect(normalFromStore.count == 3)
        #expect(normalFromStore[0].kind == .openTab)
        #expect(normalFromStore[0].tabID == tabID)
        #expect(normalFromStore[1].kind == .bookmark)
        #expect(normalFromStore[1].url == "https://swift.org/blog")
        #expect(normalFromStore[2].kind == .history)
        #expect(normalFromStore[2].url == "https://forums.swift.org/t/concurrency")

        // Incognito via BookmarkHistoryStore overload must exclude all history items.
        let incognitoFromStore = reloaded.suggestions(
            for: "swift",
            store: store,
            openTabs: openTabs,
            isIncognito: true,
            limit: 6
        )
        #expect(incognitoFromStore.allSatisfy { $0.kind != .history })
        #expect(incognitoFromStore.contains { $0.kind == .openTab && $0.tabID == tabID })
        #expect(incognitoFromStore.contains { $0.kind == .bookmark && $0.url == "https://swift.org/blog" })
        #expect(incognitoFromStore.contains { $0.kind == .search })
    }
}
