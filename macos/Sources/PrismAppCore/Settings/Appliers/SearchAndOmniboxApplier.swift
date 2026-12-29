import Combine
import Foundation
import os
import PrismCoreBindings
import PrismCoreService

// MARK: - Custom Search Engine Shortcut Model

/// User-defined Omnibox keyword shortcut (for example keyword `"gh"` with template
/// `"https://github.com/search?q=%s"`) supporting strict RFC 3986 percent-encoding
/// and fail-closed `http`/`https`-only URL template validation.
public struct CustomSearchEngineEntry: Identifiable, Sendable, Codable, Equatable, Hashable {
    public let id: String
    public let name: String
    /// Normalized lowercase, whitespace-free keyword (e.g. `"gh"`, `"yt"`, `"mdn"`).
    public let keyword: String
    /// Template containing `%s` placeholder and strictly using `http://` or `https://`.
    public let urlTemplate: String

    public init(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        keyword: String,
        urlTemplate: String
    ) {
        self.id = id
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.keyword = Self.normalizeKeyword(keyword)
        self.urlTemplate = urlTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Normalizes a search shortcut keyword (trimmed and lowercased).
    public static func normalizeKeyword(_ rawKeyword: String) -> String {
        rawKeyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Returns `true` when `keyword` is non-empty, contains no whitespace or control characters,
    /// and `urlTemplate` passes strict `http`/`https` template safety validation.
    public var isValid: Bool {
        Self.isValidKeyword(keyword) && Self.isValidURLTemplate(urlTemplate)
    }

    /// Validates that a shortcut keyword is non-empty and free of whitespace or ASCII control characters.
    public static func isValidKeyword(_ keyword: String) -> Bool {
        let normalized = normalizeKeyword(keyword)
        guard !normalized.isEmpty else { return false }
        for scalar in normalized.unicodeScalars {
            if scalar.value == 0 || scalar.value < 0x20 || scalar.value == 0x7F {
                return false
            }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return false
            }
        }
        return true
    }

    /// Strictly validates that `template`:
    /// 1. Contains no ASCII control characters, whitespace, or backslashes;
    /// 2. Explicitly begins with `http://` or `https://`;
    /// 3. Contains at least one `%s` placeholder;
    /// 4. Resolves to a valid `http`/`https` URL with non-empty host and no embedded credentials;
    /// 5. Never allows `%s` to mutate the scheme, host, or authority (preventing host/scheme injection).
    public static func isValidURLTemplate(_ template: String) -> Bool {
        let trimmed = template.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.contains("%s") else {
            return false
        }

        for scalar in trimmed.unicodeScalars {
            if scalar.value == 0 || scalar.value < 0x20 || scalar.value == 0x7F || scalar == "\\" {
                return false
            }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return false
            }
        }

        let lower = trimmed.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else {
            return false
        }

        let probeA = trimmed.replacingOccurrences(of: "%s", with: "prismprobealpha")
        let probeB = trimmed.replacingOccurrences(of: "%s", with: "prismprobebeta")

        guard let compA = URLComponents(string: probeA),
              let compB = URLComponents(string: probeB),
              let schemeA = compA.scheme?.lowercased(),
              let schemeB = compB.scheme?.lowercased(),
              (schemeA == "http" || schemeA == "https"),
              schemeA == schemeB,
              let hostA = compA.host?.lowercased(),
              let hostB = compB.host?.lowercased(),
              !hostA.isEmpty,
              hostA == hostB,
              compA.user == nil,
              compA.password == nil,
              compB.user == nil,
              compB.password == nil,
              compA.port == compB.port,
              compA.url != nil
        else {
            return false
        }

        return true
    }

    /// RFC 3986 unreserved percent-encoding (`A-Z`, `a-z`, `0-9`, `-`, `.`, `_`, `~`) for query values.
    /// Strictly encodes spaces, `&`, `=`, `?`, `#`, `+`, `/`, `%`, and all UTF-8 / CJK bytes.
    public static func percentEncodeQueryValue(_ query: String) -> String {
        var encoded = String()
        encoded.reserveCapacity(query.utf8.count * 2)
        let hexDigits: [Character] = [
            "0", "1", "2", "3", "4", "5", "6", "7",
            "8", "9", "A", "B", "C", "D", "E", "F",
        ]
        for byte in query.utf8 {
            let isUnreserved =
                (byte >= 0x41 && byte <= 0x5A) // A-Z
                || (byte >= 0x61 && byte <= 0x7A) // a-z
                || (byte >= 0x30 && byte <= 0x39) // 0-9
                || byte == 0x2D // -
                || byte == 0x2E // .
                || byte == 0x5F // _
                || byte == 0x7E // ~
            if isUnreserved {
                encoded.append(Character(UnicodeScalar(byte)))
            } else {
                encoded.append("%")
                encoded.append(hexDigits[Int(byte >> 4)])
                encoded.append(hexDigits[Int(byte & 0x0F)])
            }
        }
        return encoded
    }

    /// Substitutes `%s` in `urlTemplate` with the strictly RFC 3986 percent-encoded `query`.
    /// Returns `nil` if the entry (`keyword` or `urlTemplate`) is invalid or `query` is blank.
    public func searchURL(for query: String) -> String? {
        guard isValid else {
            return nil
        }
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            return nil
        }

        let encoded = Self.percentEncodeQueryValue(trimmedQuery)
        let candidate = urlTemplate.replacingOccurrences(of: "%s", with: encoded)
        guard let components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = components.host,
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              let finalURL = components.url
        else {
            return nil
        }

        return finalURL.absoluteString
    }
}

// MARK: - Local Omnibox Suggestion Models

/// Classification of a local-only Omnibox autocomplete suggestion item.
public enum OmniboxSuggestionKind: String, Sendable, Codable, Equatable, Hashable {
    case openTab
    case bookmark
    case history
    case search
}

/// Immutable, local-only Omnibox autocomplete suggestion item.
public struct OmniboxSuggestionItem: Identifiable, Sendable, Equatable {
    public let id: String
    public let kind: OmniboxSuggestionKind
    public let title: String
    public let subtitle: String
    public let url: String
    public let tabID: UUID?
    public let score: Double

    public init(
        id: String,
        kind: OmniboxSuggestionKind,
        title: String,
        subtitle: String,
        url: String,
        tabID: UUID? = nil,
        score: Double
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.url = url
        self.tabID = tabID
        self.score = score
    }
}

// MARK: - Search & Omnibox Live Settings Applier

/// Live Settings applier for Search Engines, Custom Keyword Shortcuts, and zero-leak local
/// Omnibox autocomplete suggestions.
///
/// Guarantees:
/// - Listens to `BraveAppearanceBroadcast.didChangeShowOmniboxSuggestionsNotification` and
///   `BrowserPreferencesBroadcast.didChangeSearchEnginesNotification` (plus legacy
///   `SearchEnginePreferenceBroadcast.didChangeNotification`) via a leak-free RAII observer box.
/// - Strictly separates normal-window (`selectedSearchEngine`) and incognito-window
///   (`selectedPrivateSearchEngine`) search engines across all 8 `ExtendedSearchEngine` providers.
/// - Validates and percent-encodes custom keyword shortcuts (`http`/`https` templates only).
/// - Produces 100% local Omnibox suggestions with zero network calls, strictly blocking Zero-AI
///   sensitive domains and non-`http(s)` URLs, returning `[]` immediately when disabled, and never
///   reading normal browsing history in incognito mode.
@MainActor
public final class SearchAndOmniboxApplier: ObservableObject {
    public static let showOmniboxSuggestionsDefaultsKey = "com.projectprism.browser.showOmniboxSuggestions"
    public static let customSearchEnginesDefaultsKey = "com.projectprism.browser.customSearchEngines"

    @Published public private(set) var showOmniboxSuggestions: Bool
    @Published public private(set) var selectedSearchEngine: ExtendedSearchEngine
    @Published public private(set) var selectedPrivateSearchEngine: ExtendedSearchEngine
    @Published public private(set) var customSearchEngines: [CustomSearchEngineEntry]

    /// Optional integration hooks invoked immediately on state transitions.
    public var onShowOmniboxSuggestionsChanged: ((Bool) -> Void)?
    public var onSearchEnginesChanged: ((_ normal: ExtendedSearchEngine, _ privateEngine: ExtendedSearchEngine) -> Void)?
    public var onCustomSearchEnginesChanged: (([CustomSearchEngineEntry]) -> Void)?

    private let preferencesStore: UserDefaults?
    private let browserPrefs: BrowserPreferencesStore
    private let notificationCenter: NotificationCenter
    private let observerBox: SearchOmniboxNotificationObserverBox
    private let zeroAiEvaluator: ZeroAiPolicyEvaluator
    private let securityPolicyProvider: (@Sendable () -> SecurityPolicyConfig)?
    private let indexCacheLock = OSAllocatedUnfairLock<OmniboxIndexCacheBox>(initialState: OmniboxIndexCacheBox())

    private struct SecurityPolicyFingerprint: Sendable, Equatable {
        let zeroAiDomainsEnabled: Bool
        let userAllowlistDomains: [String]

        init(_ policy: SecurityPolicyConfig) {
            self.zeroAiDomainsEnabled = policy.zeroAiDomainsEnabled
            self.userAllowlistDomains = policy.userAllowlistDomains
        }
    }

    private struct OmniboxIndexCacheKey: Sendable, Equatable {
        let storeIdentity: UInt
        let bookmarksVersion: UInt64
        let historyVersion: UInt64
        let includesHistory: Bool
        let policyFingerprint: SecurityPolicyFingerprint
    }

    private struct IndexedBookmarkEntry: Sendable {
        let canonicalURL: String
        let bareHost: String
        let dedupKey: String
        let displayTitle: String
        let foldedTitle: String
        let foldedHost: String
        let foldedBareHost: String
        let foldedURL: String
    }

    private struct IndexedHistoryEntry: Sendable {
        let canonicalURL: String
        let bareHost: String
        let dedupKey: String
        let displayTitle: String
        let foldedTitle: String
        let foldedHost: String
        let foldedBareHost: String
        let foldedURL: String
        let frequencyBoost: Double
        let lastVisitedAt: Date?
    }

    private final class OmniboxSearchIndex: Sendable {
        let key: OmniboxIndexCacheKey
        let bookmarks: [IndexedBookmarkEntry]
        let history: [IndexedHistoryEntry]

        init(
            key: OmniboxIndexCacheKey,
            bookmarks: [IndexedBookmarkEntry],
            history: [IndexedHistoryEntry]
        ) {
            self.key = key
            self.bookmarks = bookmarks
            self.history = history
        }
    }

    private struct OmniboxIndexCacheBox: Sendable {
        var normalIndex: OmniboxSearchIndex?
        var incognitoIndex: OmniboxSearchIndex?
        var isPrewarmingNormal: Bool = false
        var isPrewarmingIncognito: Bool = false
    }

    /// Snapshot of main-actor configuration passed safely to off-main-thread Omnibox suggestion queries.
    private struct AsyncQueryContext: Sendable {
        let showOmniboxSuggestions: Bool
        let selectedSearchEngine: ExtendedSearchEngine
        let selectedPrivateSearchEngine: ExtendedSearchEngine
        let customSearchEngines: [CustomSearchEngineEntry]
        let zeroAiEvaluator: ZeroAiPolicyEvaluator
        let effectivePolicy: SecurityPolicyConfig
    }

    // Disjoint tier score bands guaranteeing deterministic priority:
    // Open Tabs > Bookmarks > High-Frequency History > Default Search Engine
    private enum TierBaseScore {
        static let openTab: Double = 4_000.0
        static let bookmark: Double = 3_000.0
        static let history: Double = 2_000.0
        static let search: Double = 1_000.0
    }

    public init(
        preferencesStore: UserDefaults? = .standard,
        notificationCenter: NotificationCenter = .default,
        zeroAiConfigPath: String = "",
        securityPolicyProvider: (@Sendable () -> SecurityPolicyConfig)? = nil,
        initialCustomSearchEngines: [CustomSearchEngineEntry]? = nil
    ) {
        self.preferencesStore = preferencesStore
        let prefs = BrowserPreferencesStore(userDefaults: preferencesStore)
        self.browserPrefs = prefs
        self.notificationCenter = notificationCenter
        self.observerBox = SearchOmniboxNotificationObserverBox(center: notificationCenter)
        self.zeroAiEvaluator = ZeroAiPolicyEvaluator(zeroAiConfigPath: zeroAiConfigPath)
        self.securityPolicyProvider = securityPolicyProvider

        if let store = preferencesStore,
           store.object(forKey: Self.showOmniboxSuggestionsDefaultsKey) != nil
        {
            self.showOmniboxSuggestions = store.bool(forKey: Self.showOmniboxSuggestionsDefaultsKey)
        } else {
            self.showOmniboxSuggestions = true
        }

        self.selectedSearchEngine = prefs.loadDefaultExtendedSearchEngine()
        self.selectedPrivateSearchEngine = prefs.loadPrivateExtendedSearchEngine()

        let loadedCustom: [CustomSearchEngineEntry]
        if let initialCustomSearchEngines {
            loadedCustom = initialCustomSearchEngines
        } else {
            loadedCustom = prefs.loadCodable(
                [CustomSearchEngineEntry].self,
                forKey: Self.customSearchEnginesDefaultsKey,
                default: []
            )
        }
        self.customSearchEngines = Self.deduplicatedValidEntries(loadedCustom)

        installNotificationObservers()
    }

    // MARK: - Search Engine & Preference State Accessors

    /// Returns the effective default search engine for normal or incognito windows.
    public func activeSearchEngine(isIncognito: Bool) -> ExtendedSearchEngine {
        isIncognito ? selectedPrivateSearchEngine : selectedSearchEngine
    }

    /// Updates `showOmniboxSuggestions`, persists to `preferencesStore`, and optionally broadcasts.
    public func setShowOmniboxSuggestions(_ enabled: Bool, broadcast: Bool = false) {
        let changed = showOmniboxSuggestions != enabled
        showOmniboxSuggestions = enabled
        preferencesStore?.set(enabled, forKey: Self.showOmniboxSuggestionsDefaultsKey)
        if changed {
            onShowOmniboxSuggestionsChanged?(enabled)
        }
        if broadcast {
            BraveAppearanceBroadcast.postShowOmniboxSuggestionsChanged(enabled, center: notificationCenter)
        }
    }

    /// Updates both normal and private search engines, persists to `BrowserPreferencesStore`,
    /// and optionally broadcasts across windows.
    public func setSearchEngines(
        normal: ExtendedSearchEngine,
        privateEngine: ExtendedSearchEngine,
        broadcast: Bool = false
    ) {
        let changed = selectedSearchEngine != normal || selectedPrivateSearchEngine != privateEngine
        selectedSearchEngine = normal
        selectedPrivateSearchEngine = privateEngine
        browserPrefs.saveDefaultExtendedSearchEngine(normal)
        browserPrefs.savePrivateExtendedSearchEngine(privateEngine)
        if changed {
            onSearchEnginesChanged?(normal, privateEngine)
        }
        if broadcast {
            BrowserPreferencesBroadcast.postSearchEnginesChanged(
                defaultEngine: normal,
                privateEngine: privateEngine,
                center: notificationCenter
            )
        }
    }

    /// Adds or updates a validated custom search engine entry (keyed by normalized keyword).
    /// Returns `false` and makes no mutation if the entry's keyword or `http(s)` `%s` template is invalid.
    @discardableResult
    public func upsertCustomSearchEngine(_ entry: CustomSearchEngineEntry) -> Bool {
        guard entry.isValid else {
            return false
        }
        var updated = customSearchEngines
        if let existingIndex = updated.firstIndex(where: { $0.keyword == entry.keyword }) {
            updated[existingIndex] = entry
        } else {
            updated.append(entry)
        }
        customSearchEngines = updated
        persistCustomSearchEngines()
        onCustomSearchEnginesChanged?(updated)
        return true
    }

    /// Removes the custom search engine matching `keyword` (case-insensitive).
    @discardableResult
    public func removeCustomSearchEngine(keyword: String) -> Bool {
        let normalized = CustomSearchEngineEntry.normalizeKeyword(keyword)
        let beforeCount = customSearchEngines.count
        customSearchEngines.removeAll { $0.keyword == normalized }
        guard customSearchEngines.count != beforeCount else {
            return false
        }
        persistCustomSearchEngines()
        onCustomSearchEnginesChanged?(customSearchEngines)
        return true
    }

    /// Replaces the custom search engines list with all valid deduplicated entries.
    public func replaceCustomSearchEngines(_ entries: [CustomSearchEngineEntry]) {
        let cleaned = Self.deduplicatedValidEntries(entries)
        customSearchEngines = cleaned
        persistCustomSearchEngines()
        onCustomSearchEnginesChanged?(cleaned)
    }

    /// Inspects `rawInput` for a matching custom keyword shortcut (`"<keyword> <non-empty-query>"`).
    /// Returns `nil` when no valid keyword matches or when no query follows the keyword.
    public func matchedCustomSearchEngine(
        for rawInput: String
    ) -> (entry: CustomSearchEngineEntry, query: String)? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let firstWhitespace = trimmed.firstIndex(where: { $0.isWhitespace })
        else {
            return nil
        }

        let keywordToken = CustomSearchEngineEntry.normalizeKeyword(String(trimmed[..<firstWhitespace]))
        guard !keywordToken.isEmpty else {
            return nil
        }

        let remainder = trimmed[firstWhitespace...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remainder.isEmpty else {
            return nil
        }

        guard let match = customSearchEngines.first(where: {
            $0.keyword == keywordToken && $0.isValid
        }) else {
            return nil
        }

        return (match, remainder)
    }

    // MARK: - Navigation Input Resolution

    /// Resolves Omnibox navigation input:
    /// 1. Matches registered custom search engine keyword shortcuts (`"<keyword> <query>"`),
    ///    strictly validating `http`/`https` templates and RFC 3986 percent-encoding `%s`;
    /// 2. Otherwise resolves via `AddressBarInputResolver.resolve(_:extendedSearchEngine:)` using
    ///    `selectedSearchEngine` (normal window) or `selectedPrivateSearchEngine` (incognito window).
    public func resolveNavigationInput(_ rawInput: String, isIncognito: Bool) -> String {
        if let matched = matchedCustomSearchEngine(for: rawInput),
           let customURL = matched.entry.searchURL(for: matched.query)
        {
            return customURL
        }

        let activeEngine = activeSearchEngine(isIncognito: isIncognito)
        return AddressBarInputResolver.resolve(rawInput, extendedSearchEngine: activeEngine)
    }

    // MARK: - Pure-Local Zero-Leak Omnibox Autocomplete Engine

    /// Computes ranked, pure-local Omnibox autocomplete suggestions.
    ///
    /// Privacy & Security Guarantees:
    /// - Strictly returns `[]` whenever `showOmniboxSuggestions == false`.
    /// - Performs zero network requests.
    /// - Rejects all non-`http(s)` URLs (`prism://`, `file://`, `javascript:`, `data:`, `chrome-extension:`, etc.)
    ///   and all Zero-AI sensitive domains (banking, password managers, healthcare, tax portals).
    /// - In incognito mode (`isIncognito == true`), normal browsing `history` is never read or returned.
    /// - Priority order: Open Tab Switch > Bookmark Title/Domain Prefix > High-Frequency History >
    ///   Current Default Search Engine Query (bilingual CJK + English case-insensitive matching).
    /// - Uses zero-allocation ASCII pre-filtering before `URLComponents` / Zero-AI validation so even
    ///   cold queries over 35,000+ history entries execute in milliseconds instead of seconds.
    public func suggestions(
        for query: String,
        bookmarks: [ImportedBookmark],
        history: [ImportedHistoryEntry],
        openTabs: [(id: UUID, title: String, url: String)],
        isIncognito: Bool,
        limit: Int = 6
    ) -> [OmniboxSuggestionItem] {
        let ctx = captureAsyncQueryContext()
        return Self.computeSuggestionsFromRawArrays(
            for: query,
            bookmarks: bookmarks,
            history: history,
            openTabs: openTabs,
            isIncognito: isIncognito,
            limit: limit,
            context: ctx
        )
    }

    /// Convenience overload sourcing bookmarks and history directly from `BookmarkHistoryStore`.
    /// Uses a version-stamped, pre-folded, Zero-AI-filtered in-memory index keyed by
    /// `(storeIdentity, bookmarksVersion, historyVersion, isIncognito, policyFingerprint)` when warm,
    /// and a fast two-phase pre-filtered scan when cold (triggering background index warm-up) so
    /// keystrokes never stall on 35,000+ history entries.
    public func suggestions(
        for query: String,
        store: BookmarkHistoryStore,
        openTabs: [(id: UUID, title: String, url: String)],
        isIncognito: Bool,
        limit: Int = 6
    ) -> [OmniboxSuggestionItem] {
        let ctx = captureAsyncQueryContext()
        return Self.computeSuggestionsFromStore(
            for: query,
            store: store,
            openTabs: openTabs,
            isIncognito: isIncognito,
            limit: limit,
            context: ctx,
            indexCacheLock: indexCacheLock,
            scheduleBackgroundWarmupIfCold: true
        )
    }

    /// Off-main-thread Omnibox suggestion query designed for live address bar keystrokes:
    /// runs zero-allocation pre-filtering / cached-index lookup on a background cooperative thread
    /// so `@MainActor` typing stays strictly non-blocking (< 0.1ms main-thread overhead).
    public func suggestionsAsync(
        for query: String,
        store: BookmarkHistoryStore,
        openTabs: [(id: UUID, title: String, url: String)],
        isIncognito: Bool,
        limit: Int = 6
    ) async -> [OmniboxSuggestionItem] {
        guard showOmniboxSuggestions else {
            return []
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else {
            return []
        }

        let ctx = captureAsyncQueryContext()
        let cacheLock = indexCacheLock
        return await Task.detached(priority: .userInitiated) {
            if Task.isCancelled { return [] }
            return Self.computeSuggestionsFromStore(
                for: query,
                store: store,
                openTabs: openTabs,
                isIncognito: isIncognito,
                limit: limit,
                context: ctx,
                indexCacheLock: cacheLock,
                scheduleBackgroundWarmupIfCold: true
            )
        }.value
    }

    /// Pre-builds the pre-folded, Zero-AI-filtered Omnibox search index on a background utility task
    /// so the user's very first address bar keystroke hits a warm index immediately.
    public func prewarmIndexInBackground(
        store: BookmarkHistoryStore,
        isIncognito: Bool
    ) {
        guard showOmniboxSuggestions else { return }
        let ctx = captureAsyncQueryContext()
        Self.scheduleBackgroundIndexBuild(
            store: store,
            isIncognito: isIncognito,
            context: ctx,
            indexCacheLock: indexCacheLock
        )
    }

    /// Awaits building and caching the version-stamped Omnibox search index off the main thread.
    public func prewarmIndex(
        store: BookmarkHistoryStore,
        isIncognito: Bool
    ) async {
        guard showOmniboxSuggestions else { return }
        let ctx = captureAsyncQueryContext()
        let cacheLock = indexCacheLock
        await Task.detached(priority: .utility) {
            let builtIndex = Self.buildSearchIndex(
                store: store,
                isIncognito: isIncognito,
                context: ctx
            )
            cacheLock.withLock { box in
                if isIncognito {
                    box.incognitoIndex = builtIndex
                    box.isPrewarmingIncognito = false
                } else {
                    box.normalIndex = builtIndex
                    box.isPrewarmingNormal = false
                }
            }
        }.value
    }

    private func captureAsyncQueryContext() -> AsyncQueryContext {
        AsyncQueryContext(
            showOmniboxSuggestions: showOmniboxSuggestions,
            selectedSearchEngine: selectedSearchEngine,
            selectedPrivateSearchEngine: selectedPrivateSearchEngine,
            customSearchEngines: customSearchEngines,
            zeroAiEvaluator: zeroAiEvaluator,
            effectivePolicy: securityPolicyProvider?() ?? .safeDefault
        )
    }

    private nonisolated static func computeSuggestionsFromStore(
        for query: String,
        store: BookmarkHistoryStore,
        openTabs: [(id: UUID, title: String, url: String)],
        isIncognito: Bool,
        limit: Int,
        context: AsyncQueryContext,
        indexCacheLock: OSAllocatedUnfairLock<OmniboxIndexCacheBox>,
        scheduleBackgroundWarmupIfCold: Bool
    ) -> [OmniboxSuggestionItem] {
        guard context.showOmniboxSuggestions else {
            return []
        }
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty, limit > 0 else {
            return []
        }

        let versions = store.dataVersion
        let expectedKey = OmniboxIndexCacheKey(
            storeIdentity: store.storeIdentity,
            bookmarksVersion: versions.bookmarks,
            historyVersion: isIncognito ? 0 : versions.history,
            includesHistory: !isIncognito,
            policyFingerprint: SecurityPolicyFingerprint(context.effectivePolicy)
        )

        let cachedIndex: OmniboxSearchIndex? = indexCacheLock.withLock { box in
            let candidate = isIncognito ? box.incognitoIndex : box.normalIndex
            return (candidate?.key == expectedKey) ? candidate : nil
        }

        if let cachedIndex {
            return computeSuggestionsFromIndex(
                trimmedQuery: trimmedQuery,
                index: cachedIndex,
                openTabs: openTabs,
                isIncognito: isIncognito,
                limit: limit,
                context: context
            )
        }

        // Cold path: use two-phase pre-filtered scan (milliseconds even on 35,000+ entries)
        // without blocking this keystroke on a full 35k-entry URLComponents index build,
        // and warm up the versioned index in the background for subsequent keystrokes.
        let source = store.omniboxSourceSnapshot(includeHistory: !isIncognito)
        let results = computeSuggestionsFromRawArrays(
            for: trimmedQuery,
            bookmarks: source.bookmarks,
            history: source.history,
            openTabs: openTabs,
            isIncognito: isIncognito,
            limit: limit,
            context: context
        )

        if scheduleBackgroundWarmupIfCold {
            scheduleBackgroundIndexBuild(
                store: store,
                isIncognito: isIncognito,
                context: context,
                indexCacheLock: indexCacheLock
            )
        }
        return results
    }

    private nonisolated static func scheduleBackgroundIndexBuild(
        store: BookmarkHistoryStore,
        isIncognito: Bool,
        context: AsyncQueryContext,
        indexCacheLock: OSAllocatedUnfairLock<OmniboxIndexCacheBox>
    ) {
        let versions = store.dataVersion
        let expectedKey = OmniboxIndexCacheKey(
            storeIdentity: store.storeIdentity,
            bookmarksVersion: versions.bookmarks,
            historyVersion: isIncognito ? 0 : versions.history,
            includesHistory: !isIncognito,
            policyFingerprint: SecurityPolicyFingerprint(context.effectivePolicy)
        )

        let shouldStart: Bool = indexCacheLock.withLock { box in
            if isIncognito {
                if box.incognitoIndex?.key == expectedKey || box.isPrewarmingIncognito {
                    return false
                }
                box.isPrewarmingIncognito = true
                return true
            } else {
                if box.normalIndex?.key == expectedKey || box.isPrewarmingNormal {
                    return false
                }
                box.isPrewarmingNormal = true
                return true
            }
        }
        guard shouldStart else { return }

        Task.detached(priority: .utility) {
            let builtIndex = buildSearchIndex(
                store: store,
                isIncognito: isIncognito,
                context: context
            )
            indexCacheLock.withLock { box in
                if isIncognito {
                    box.incognitoIndex = builtIndex
                    box.isPrewarmingIncognito = false
                } else {
                    box.normalIndex = builtIndex
                    box.isPrewarmingNormal = false
                }
            }
        }
    }

    private nonisolated static func buildSearchIndex(
        store: BookmarkHistoryStore,
        isIncognito: Bool,
        context: AsyncQueryContext
    ) -> OmniboxSearchIndex {
        let source = store.omniboxSourceSnapshot(includeHistory: !isIncognito)
        let key = OmniboxIndexCacheKey(
            storeIdentity: store.storeIdentity,
            bookmarksVersion: source.bookmarksVersion,
            historyVersion: isIncognito ? 0 : source.historyVersion,
            includesHistory: !isIncognito,
            policyFingerprint: SecurityPolicyFingerprint(context.effectivePolicy)
        )

        var indexedBookmarks: [IndexedBookmarkEntry] = []
        indexedBookmarks.reserveCapacity(source.bookmarks.count)
        for bookmark in source.bookmarks {
            guard let validated = validateSuggestibleURL(
                bookmark.url,
                policy: context.effectivePolicy,
                zeroAiEvaluator: context.zeroAiEvaluator
            ) else {
                continue
            }
            let displayTitle = cleanDisplayTitle(bookmark.title, fallbackHost: validated.bareHost)
            indexedBookmarks.append(
                IndexedBookmarkEntry(
                    canonicalURL: validated.canonicalURL,
                    bareHost: validated.bareHost,
                    dedupKey: validated.dedupKey,
                    displayTitle: displayTitle,
                    foldedTitle: foldForMatching(bookmark.title),
                    foldedHost: foldForMatching(validated.host),
                    foldedBareHost: foldForMatching(validated.bareHost),
                    foldedURL: foldForMatching(validated.canonicalURL)
                )
            )
        }

        var indexedHistory: [IndexedHistoryEntry] = []
        if !isIncognito {
            indexedHistory.reserveCapacity(source.history.count)
            for entry in source.history {
                guard let validated = validateSuggestibleURL(
                    entry.url,
                    policy: context.effectivePolicy,
                    zeroAiEvaluator: context.zeroAiEvaluator
                ) else {
                    continue
                }
                let visits = max(1, entry.visitCount)
                let frequencyBoost = min(320.0, log2(Double(visits) + 1.0) * 45.0)
                let displayTitle = cleanDisplayTitle(entry.title, fallbackHost: validated.bareHost)
                indexedHistory.append(
                    IndexedHistoryEntry(
                        canonicalURL: validated.canonicalURL,
                        bareHost: validated.bareHost,
                        dedupKey: validated.dedupKey,
                        displayTitle: displayTitle,
                        foldedTitle: foldForMatching(entry.title),
                        foldedHost: foldForMatching(validated.host),
                        foldedBareHost: foldForMatching(validated.bareHost),
                        foldedURL: foldForMatching(validated.canonicalURL),
                        frequencyBoost: frequencyBoost,
                        lastVisitedAt: entry.lastVisitedAt
                    )
                )
            }
            // Sort by descending frequencyBoost (tie-broken by recency) so indexed queries can
            // mathematically `break` once no remaining entry can beat the current K-th best score.
            indexedHistory.sort { lhs, rhs in
                if lhs.frequencyBoost != rhs.frequencyBoost {
                    return lhs.frequencyBoost > rhs.frequencyBoost
                }
                return (lhs.lastVisitedAt ?? .distantPast) > (rhs.lastVisitedAt ?? .distantPast)
            }
        }

        return OmniboxSearchIndex(
            key: key,
            bookmarks: indexedBookmarks,
            history: indexedHistory
        )
    }

    private nonisolated static func computeSuggestionsFromIndex(
        trimmedQuery: String,
        index: OmniboxSearchIndex,
        openTabs: [(id: UUID, title: String, url: String)],
        isIncognito: Bool,
        limit: Int,
        context: AsyncQueryContext
    ) -> [OmniboxSuggestionItem] {
        let foldedQuery = foldForMatching(trimmedQuery)
        let queryTokens = foldedQuery
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !queryTokens.isEmpty else {
            return []
        }
        let preparedTokens = prepareQueryTokens(queryTokens)

        var bestByNormalizedURL: [String: OmniboxSuggestionItem] = [:]

        func recordCandidate(_ item: OmniboxSuggestionItem, normalizedKey: String) {
            if let existing = bestByNormalizedURL[normalizedKey] {
                if item.score > existing.score {
                    bestByNormalizedURL[normalizedKey] = item
                }
            } else {
                bestByNormalizedURL[normalizedKey] = item
            }
        }

        // 1. Open Tabs (highest tier)
        for tab in openTabs {
            guard fastCandidateMightMatch(
                preparedTokens: preparedTokens,
                rawTitle: tab.title,
                rawURL: tab.url
            ) else {
                continue
            }
            guard let validated = validateSuggestibleURL(
                tab.url,
                policy: context.effectivePolicy,
                zeroAiEvaluator: context.zeroAiEvaluator
            ) else {
                continue
            }
            guard let matchBoost = computeMatchBoost(
                foldedQuery: foldedQuery,
                queryTokens: queryTokens,
                title: tab.title,
                host: validated.host,
                bareHost: validated.bareHost,
                url: validated.canonicalURL,
                exactBoost: 300.0,
                prefixBoost: 220.0,
                containsBoost: 120.0,
                urlPathBoost: 70.0
            ) else {
                continue
            }

            let displayTitle = cleanDisplayTitle(tab.title, fallbackHost: validated.bareHost)
            let item = OmniboxSuggestionItem(
                id: "tab:\(tab.id.uuidString.lowercased())",
                kind: .openTab,
                title: displayTitle,
                subtitle: "切換至分頁 · \(validated.bareHost)",
                url: validated.canonicalURL,
                tabID: tab.id,
                score: TierBaseScore.openTab + matchBoost
            )
            recordCandidate(item, normalizedKey: validated.dedupKey)
        }

        // 2. Bookmarks (pre-validated & pre-folded)
        let foldedQueryBytes = Array(foldedQuery.utf8)
        for bookmark in index.bookmarks {
            guard let matchBoost = computeMatchBoostPreFolded(
                foldedQuery: foldedQuery,
                foldedQueryBytes: foldedQueryBytes,
                preparedTokens: preparedTokens,
                foldedTitle: bookmark.foldedTitle,
                foldedHost: bookmark.foldedHost,
                foldedBareHost: bookmark.foldedBareHost,
                foldedURL: bookmark.foldedURL,
                exactBoost: 320.0,
                prefixBoost: 240.0,
                containsBoost: 140.0,
                urlPathBoost: 80.0
            ) else {
                continue
            }

            let item = OmniboxSuggestionItem(
                id: "bookmark:\(bookmark.dedupKey)",
                kind: .bookmark,
                title: bookmark.displayTitle,
                subtitle: bookmark.canonicalURL,
                url: bookmark.canonicalURL,
                tabID: nil,
                score: TierBaseScore.bookmark + matchBoost
            )
            recordCandidate(item, normalizedKey: bookmark.dedupKey)
        }

        // 3. High-Frequency History (pre-validated & pre-folded; bypassed in incognito mode)
        // Bounded top-K retention avoids inserting & sorting 35,000+ entries on broad 1-letter queries like "m".
        if !isIncognito && index.key.includesHistory {
            let now = Date()
            let maxHistoryCandidates = max(limit, 1)
            var topHistory: [OmniboxSuggestionItem] = []
            topHistory.reserveCapacity(maxHistoryCandidates + 1)
            var minTopHistoryScore: Double = -Double.infinity

            for entry in index.history {
                // Exact upper-bound early termination: since `index.history` is sorted by descending
                // `frequencyBoost`, once even `exactBoost (180.0) + maxRecencyBoost (45.0)` cannot
                // reach `minTopHistoryScore`, no subsequent entry can enter the top-K results.
                if topHistory.count >= maxHistoryCandidates
                    && (TierBaseScore.history + 180.0 + entry.frequencyBoost + 45.0) < minTopHistoryScore
                {
                    break
                }
                // Skip if already present in a higher-priority tier (openTab / bookmark).
                if bestByNormalizedURL[entry.dedupKey] != nil {
                    continue
                }
                guard let matchBoost = computeMatchBoostPreFolded(
                    foldedQuery: foldedQuery,
                    foldedQueryBytes: foldedQueryBytes,
                    preparedTokens: preparedTokens,
                    foldedTitle: entry.foldedTitle,
                    foldedHost: entry.foldedHost,
                    foldedBareHost: entry.foldedBareHost,
                    foldedURL: entry.foldedURL,
                    exactBoost: 180.0,
                    prefixBoost: 140.0,
                    containsBoost: 80.0,
                    urlPathBoost: 50.0
                ) else {
                    continue
                }

                let score = TierBaseScore.history + matchBoost + entry.frequencyBoost
                    + Self.recencyBoost(for: entry.lastVisitedAt, now: now)
                if topHistory.count >= maxHistoryCandidates && score < minTopHistoryScore {
                    continue
                }

                let item = OmniboxSuggestionItem(
                    id: "history:\(entry.dedupKey)",
                    kind: .history,
                    title: entry.displayTitle,
                    subtitle: entry.canonicalURL,
                    url: entry.canonicalURL,
                    tabID: nil,
                    score: score
                )
                insertBoundedHistoryCandidate(
                    item,
                    into: &topHistory,
                    maxCount: maxHistoryCandidates,
                    minScore: &minTopHistoryScore
                )
            }

            for item in topHistory {
                let dedupKey = String(item.id.dropFirst("history:".count))
                recordCandidate(item, normalizedKey: dedupKey)
            }
        }

        return finalizeRankedSuggestions(
            bestByNormalizedURL: bestByNormalizedURL,
            trimmedQuery: trimmedQuery,
            isIncognito: isIncognito,
            limit: limit,
            context: context
        )
    }

    private nonisolated static func computeSuggestionsFromRawArrays(
        for query: String,
        bookmarks: [ImportedBookmark],
        history: [ImportedHistoryEntry],
        openTabs: [(id: UUID, title: String, url: String)],
        isIncognito: Bool,
        limit: Int,
        context: AsyncQueryContext
    ) -> [OmniboxSuggestionItem] {
        guard context.showOmniboxSuggestions else {
            return []
        }

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty, limit > 0 else {
            return []
        }

        let foldedQuery = foldForMatching(trimmedQuery)
        let queryTokens = foldedQuery
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !queryTokens.isEmpty else {
            return []
        }
        let preparedTokens = prepareQueryTokens(queryTokens)

        var bestByNormalizedURL: [String: OmniboxSuggestionItem] = [:]

        func recordCandidate(_ item: OmniboxSuggestionItem, normalizedKey: String) {
            if let existing = bestByNormalizedURL[normalizedKey] {
                if item.score > existing.score {
                    bestByNormalizedURL[normalizedKey] = item
                }
            } else {
                bestByNormalizedURL[normalizedKey] = item
            }
        }

        // 1. Open Tabs (highest tier: switch to already-open tab)
        for tab in openTabs {
            guard fastCandidateMightMatch(
                preparedTokens: preparedTokens,
                rawTitle: tab.title,
                rawURL: tab.url
            ) else {
                continue
            }
            guard let validated = validateSuggestibleURL(
                tab.url,
                policy: context.effectivePolicy,
                zeroAiEvaluator: context.zeroAiEvaluator
            ) else {
                continue
            }
            guard let matchBoost = computeMatchBoost(
                foldedQuery: foldedQuery,
                queryTokens: queryTokens,
                title: tab.title,
                host: validated.host,
                bareHost: validated.bareHost,
                url: validated.canonicalURL,
                exactBoost: 300.0,
                prefixBoost: 220.0,
                containsBoost: 120.0,
                urlPathBoost: 70.0
            ) else {
                continue
            }

            let displayTitle = cleanDisplayTitle(tab.title, fallbackHost: validated.bareHost)
            let item = OmniboxSuggestionItem(
                id: "tab:\(tab.id.uuidString.lowercased())",
                kind: .openTab,
                title: displayTitle,
                subtitle: "切換至分頁 · \(validated.bareHost)",
                url: validated.canonicalURL,
                tabID: tab.id,
                score: TierBaseScore.openTab + matchBoost
            )
            recordCandidate(item, normalizedKey: validated.dedupKey)
        }

        // 2. Bookmarks (second tier: title / domain prefix prioritized)
        for bookmark in bookmarks {
            guard fastCandidateMightMatch(
                preparedTokens: preparedTokens,
                rawTitle: bookmark.title,
                rawURL: bookmark.url
            ) else {
                continue
            }
            guard let validated = validateSuggestibleURL(
                bookmark.url,
                policy: context.effectivePolicy,
                zeroAiEvaluator: context.zeroAiEvaluator
            ) else {
                continue
            }
            guard let matchBoost = computeMatchBoost(
                foldedQuery: foldedQuery,
                queryTokens: queryTokens,
                title: bookmark.title,
                host: validated.host,
                bareHost: validated.bareHost,
                url: validated.canonicalURL,
                exactBoost: 320.0,
                prefixBoost: 240.0,
                containsBoost: 140.0,
                urlPathBoost: 80.0
            ) else {
                continue
            }

            let displayTitle = cleanDisplayTitle(bookmark.title, fallbackHost: validated.bareHost)
            let item = OmniboxSuggestionItem(
                id: "bookmark:\(validated.dedupKey)",
                kind: .bookmark,
                title: displayTitle,
                subtitle: validated.canonicalURL,
                url: validated.canonicalURL,
                tabID: nil,
                score: TierBaseScore.bookmark + matchBoost
            )
            recordCandidate(item, normalizedKey: validated.dedupKey)
        }

        // 3. High-Frequency History (third tier; strictly bypassed in incognito mode)
        // Two-phase filter + bounded top-K retention: reject non-matching entries via zero-allocation
        // UTF-8 pre-check and prune dominated scores BEFORE allocating or sorting tens of thousands of items.
        if !isIncognito {
            let now = Date()
            let foldedQueryBytes = Array(foldedQuery.utf8)
            let maxHistoryCandidates = max(limit, 1)
            var topHistory: [OmniboxSuggestionItem] = []
            topHistory.reserveCapacity(maxHistoryCandidates + 1)
            var minTopHistoryScore: Double = -Double.infinity

            for entry in history {
                let visits = max(1, entry.visitCount)
                let frequencyBoost = min(320.0, log2(Double(visits) + 1.0) * 45.0)
                let recencyBoost = Self.recencyBoost(for: entry.lastVisitedAt, now: now)
                // Upper bound pruning: even with maximum `exactBoost (180.0)`, skip immediately if
                // this entry can never beat the current K-th best history suggestion.
                if topHistory.count >= maxHistoryCandidates
                    && (TierBaseScore.history + 180.0 + frequencyBoost + recencyBoost) < minTopHistoryScore
                {
                    continue
                }

                guard fastCandidateMightMatch(
                    preparedTokens: preparedTokens,
                    rawTitle: entry.title,
                    rawURL: entry.url
                ) else {
                    continue
                }
                guard let validated = validateSuggestibleURL(
                    entry.url,
                    policy: context.effectivePolicy,
                    zeroAiEvaluator: context.zeroAiEvaluator
                ) else {
                    continue
                }
                if bestByNormalizedURL[validated.dedupKey] != nil {
                    continue
                }
                guard let matchBoost = computeMatchBoostPreFolded(
                    foldedQuery: foldedQuery,
                    foldedQueryBytes: foldedQueryBytes,
                    preparedTokens: preparedTokens,
                    foldedTitle: foldForMatching(entry.title),
                    foldedHost: foldForMatching(validated.host),
                    foldedBareHost: foldForMatching(validated.bareHost),
                    foldedURL: foldForMatching(validated.canonicalURL),
                    exactBoost: 180.0,
                    prefixBoost: 140.0,
                    containsBoost: 80.0,
                    urlPathBoost: 50.0
                ) else {
                    continue
                }

                let score = TierBaseScore.history + matchBoost + frequencyBoost + recencyBoost
                if topHistory.count >= maxHistoryCandidates && score < minTopHistoryScore {
                    continue
                }

                let displayTitle = cleanDisplayTitle(entry.title, fallbackHost: validated.bareHost)
                let item = OmniboxSuggestionItem(
                    id: "history:\(validated.dedupKey)",
                    kind: .history,
                    title: displayTitle,
                    subtitle: validated.canonicalURL,
                    url: validated.canonicalURL,
                    tabID: nil,
                    score: score
                )
                insertBoundedHistoryCandidate(
                    item,
                    into: &topHistory,
                    maxCount: maxHistoryCandidates,
                    minScore: &minTopHistoryScore
                )
            }

            for item in topHistory {
                let dedupKey = String(item.id.dropFirst("history:".count))
                recordCandidate(item, normalizedKey: dedupKey)
            }
        }

        return finalizeRankedSuggestions(
            bestByNormalizedURL: bestByNormalizedURL,
            trimmedQuery: trimmedQuery,
            isIncognito: isIncognito,
            limit: limit,
            context: context
        )
    }

    private nonisolated static func insertBoundedHistoryCandidate(
        _ item: OmniboxSuggestionItem,
        into topHistory: inout [OmniboxSuggestionItem],
        maxCount: Int,
        minScore: inout Double
    ) {
        // Deduplicate same history URL keeping the higher score.
        if let existingIdx = topHistory.firstIndex(where: { $0.id == item.id }) {
            if item.score > topHistory[existingIdx].score {
                topHistory[existingIdx] = item
                topHistory.sort(by: isHigherRankedSuggestion)
                if topHistory.count >= maxCount {
                    minScore = topHistory[maxCount - 1].score
                }
            }
            return
        }

        if topHistory.count < maxCount {
            topHistory.append(item)
            if topHistory.count == maxCount {
                topHistory.sort(by: isHigherRankedSuggestion)
                minScore = topHistory[maxCount - 1].score
            }
            return
        }

        if isHigherRankedSuggestion(item, topHistory[maxCount - 1]) {
            topHistory[maxCount - 1] = item
            topHistory.sort(by: isHigherRankedSuggestion)
            minScore = topHistory[maxCount - 1].score
        }
    }

    private nonisolated static func isHigherRankedSuggestion(
        _ lhs: OmniboxSuggestionItem,
        _ rhs: OmniboxSuggestionItem
    ) -> Bool {
        if lhs.score != rhs.score {
            return lhs.score > rhs.score
        }
        let titleCmp = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
        if titleCmp != .orderedSame {
            return titleCmp == .orderedAscending
        }
        return lhs.url < rhs.url
    }

    private nonisolated static func finalizeRankedSuggestions(
        bestByNormalizedURL: [String: OmniboxSuggestionItem],
        trimmedQuery: String,
        isIncognito: Bool,
        limit: Int,
        context: AsyncQueryContext
    ) -> [OmniboxSuggestionItem] {
        // 4. Current Default Search Engine (or matched Custom Keyword Shortcut) fallback suggestion
        let searchSuggestion = makeSearchSuggestion(
            for: trimmedQuery,
            isIncognito: isIncognito,
            context: context
        )

        var ranked = Array(bestByNormalizedURL.values)
        ranked.append(searchSuggestion)

        ranked.sort(by: isHigherRankedSuggestion)

        if ranked.count > limit {
            return Array(ranked.prefix(limit))
        }
        return ranked
    }

    // MARK: - Notification Observers (RAII Zero-Leak)

    private func installNotificationObservers() {
        let omniboxToken = notificationCenter.addObserver(
            forName: BraveAppearanceBroadcast.didChangeShowOmniboxSuggestionsNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            guard let enabled = note.userInfo?[BraveAppearanceBroadcast.isEnabledUserInfoKey] as? Bool else {
                return
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.applyExternalShowOmniboxSuggestions(enabled)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.applyExternalShowOmniboxSuggestions(enabled)
                }
            }
        }
        observerBox.add(omniboxToken)

        let enginesToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeSearchEnginesNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            let defaultRaw = note.userInfo?[BrowserPreferencesBroadcast.defaultExtendedSearchEngineUserInfoKey] as? String
            let privateRaw = note.userInfo?[BrowserPreferencesBroadcast.privateExtendedSearchEngineUserInfoKey] as? String
            let defaultEngine = defaultRaw.flatMap(ExtendedSearchEngine.init(rawValue:))
            let privateEngine = privateRaw.flatMap(ExtendedSearchEngine.init(rawValue:))
            guard defaultEngine != nil || privateEngine != nil else { return }

            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.applyExternalSearchEngines(
                        normal: defaultEngine,
                        privateEngine: privateEngine
                    )
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.applyExternalSearchEngines(
                        normal: defaultEngine,
                        privateEngine: privateEngine
                    )
                }
            }
        }
        observerBox.add(enginesToken)

        let legacyEngineToken = notificationCenter.addObserver(
            forName: SearchEnginePreferenceBroadcast.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            guard let raw = note.userInfo?[SearchEnginePreferenceBroadcast.engineRawValueUserInfoKey] as? String,
                  let legacy = SearchEnginePreference(rawValue: raw)
            else {
                return
            }
            let extended = ExtendedSearchEngine(legacy: legacy)
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.applyExternalSearchEngines(normal: extended, privateEngine: nil)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.applyExternalSearchEngines(normal: extended, privateEngine: nil)
                }
            }
        }
        observerBox.add(legacyEngineToken)
    }

    private func applyExternalShowOmniboxSuggestions(_ enabled: Bool) {
        guard showOmniboxSuggestions != enabled else { return }
        showOmniboxSuggestions = enabled
        onShowOmniboxSuggestionsChanged?(enabled)
    }

    private func applyExternalSearchEngines(
        normal: ExtendedSearchEngine?,
        privateEngine: ExtendedSearchEngine?
    ) {
        let nextNormal = normal ?? selectedSearchEngine
        let nextPrivate = privateEngine ?? selectedPrivateSearchEngine
        guard nextNormal != selectedSearchEngine || nextPrivate != selectedPrivateSearchEngine else {
            return
        }
        selectedSearchEngine = nextNormal
        selectedPrivateSearchEngine = nextPrivate
        onSearchEnginesChanged?(nextNormal, nextPrivate)
    }

    // MARK: - Private Helpers

    private struct ValidatedSuggestibleURL: Sendable {
        let canonicalURL: String
        let host: String
        let bareHost: String
        let dedupKey: String
    }

    private nonisolated static func validateSuggestibleURL(
        _ rawURL: String,
        policy: SecurityPolicyConfig,
        zeroAiEvaluator: ZeroAiPolicyEvaluator
    ) -> ValidatedSuggestibleURL? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        for byte in trimmed.utf8 {
            if byte == 0 || byte < 0x20 || byte == 0x7F || byte == 0x5C {
                return nil
            }
        }

        guard let fastParsed = fastParseStandardHttpURL(trimmed) else {
            // Fallback to full `URLComponents` for edge-case URLs (userinfo, IPv6, non-ASCII, etc.).
            guard let components = URLComponents(string: trimmed),
                  let scheme = components.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let rawHost = components.host,
                  !rawHost.isEmpty,
                  let resolvedURL = components.url
            else {
                return nil
            }
            let canonicalURL = resolvedURL.absoluteString
            if zeroAiEvaluator.isBlocked(url: trimmed, policy: policy) {
                return nil
            }
            if canonicalURL != trimmed && zeroAiEvaluator.isBlocked(url: canonicalURL, policy: policy) {
                return nil
            }
            let host = rawHost.lowercased()
            let bareHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            let dedupKey = normalizedDedupKey(components: components, scheme: scheme, host: host)
            return ValidatedSuggestibleURL(
                canonicalURL: canonicalURL,
                host: host,
                bareHost: bareHost,
                dedupKey: dedupKey
            )
        }

        // Fast-path O(labels) Zero-AI check without redundant `URLComponents` allocations.
        if zeroAiEvaluator.isBlockedParsed(
            host: fastParsed.host,
            percentEncodedPath: fastParsed.rawPath,
            policy: policy
        ) {
            return nil
        }

        return ValidatedSuggestibleURL(
            canonicalURL: fastParsed.canonicalURL,
            host: fastParsed.host,
            bareHost: fastParsed.bareHost,
            dedupKey: fastParsed.dedupKey
        )
    }

    private struct FastParsedHttpURL: Sendable {
        let canonicalURL: String
        let host: String
        let bareHost: String
        let rawPath: String
        let dedupKey: String
    }

    /// Pure-Swift UTF-8 parser for standard ASCII `http://` and `https://` URLs without Objective-C
    /// `NSURLComponents` bridging overhead (~30x faster across 35,000+ history entries).
    /// Returns `nil` for any complex/edge-case URL so callers fall back to `URLComponents`.
    private nonisolated static func fastParseStandardHttpURL(_ trimmed: String) -> FastParsedHttpURL? {
        guard isPureASCII(trimmed) else { return nil }
        let bytes = Array(trimmed.utf8)
        let count = bytes.count
        guard count >= 10 else { return nil }

        // Check scheme: `http://` (7) or `https://` (8), case-insensitive ASCII.
        let isHTTP: Bool
        let schemeEnd: Int
        let scheme: String
        if (bytes[0] | 0x20) == 0x68 // h
            && (bytes[1] | 0x20) == 0x74 // t
            && (bytes[2] | 0x20) == 0x74 // t
            && (bytes[3] | 0x20) == 0x70 // p
        {
            if bytes[4] == 0x3A && bytes[5] == 0x2F && bytes[6] == 0x2F {
                isHTTP = true
                schemeEnd = 7
                scheme = "http"
            } else if count >= 11
                && (bytes[4] | 0x20) == 0x73 // s
                && bytes[5] == 0x3A && bytes[6] == 0x2F && bytes[7] == 0x2F
            {
                isHTTP = false
                schemeEnd = 8
                scheme = "https"
            } else {
                return nil
            }
        } else {
            return nil
        }

        // Scan authority until `/`, `?`, `#`, or end; bail out to `URLComponents` on `@`, `[`, whitespace, or `%`.
        var authEnd = schemeEnd
        var colonIdx = -1
        while authEnd < count {
            let b = bytes[authEnd]
            if b == 0x2F || b == 0x3F || b == 0x23 { // / ? #
                break
            }
            if b == 0x40 || b == 0x5B || b == 0x5D || b == 0x20 || b == 0x25 || b < 0x21 {
                // @ [ ] space % or control -> let URLComponents handle
                return nil
            }
            if b == 0x3A { // :
                if colonIdx != -1 { return nil }
                colonIdx = authEnd
            }
            authEnd += 1
        }

        let hostEnd = (colonIdx != -1) ? colonIdx : authEnd
        guard hostEnd > schemeEnd else { return nil }

        // Parse optional port and reject invalid ports.
        var portSuffix = ""
        if colonIdx != -1 {
            let portStart = colonIdx + 1
            guard portStart < authEnd else { return nil }
            var portValue = 0
            for idx in portStart..<authEnd {
                let b = bytes[idx]
                guard b >= 0x30 && b <= 0x39 else { return nil }
                portValue = portValue * 10 + Int(b - 0x30)
                if portValue > 65535 { return nil }
            }
            let isDefault = (isHTTP && portValue == 80) || (!isHTTP && portValue == 443)
            if !isDefault {
                portSuffix = ":\(portValue)"
            }
        }

        // Lowercase ASCII host bytes.
        var hostBytes: [UInt8] = []
        hostBytes.reserveCapacity(hostEnd - schemeEnd)
        for idx in schemeEnd..<hostEnd {
            let b = bytes[idx]
            hostBytes.append((b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b)
        }
        let host = String(decoding: hostBytes, as: UTF8.self)
        let bareHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host

        // Scan path, query, and fragment; bail to URLComponents if whitespace/control/unescaped characters appear.
        var pathStart = authEnd
        var queryStart = -1
        var fragmentStart = -1
        var cursor = authEnd
        while cursor < count {
            let b = bytes[cursor]
            if b <= 0x20 || b == 0x7F || b == 0x3C || b == 0x3E || b == 0x22 || b == 0x7B || b == 0x7D || b == 0x7C || b == 0x5E || b == 0x60 {
                return nil
            }
            if b == 0x3F && queryStart == -1 && fragmentStart == -1 {
                queryStart = cursor
            } else if b == 0x23 && fragmentStart == -1 {
                fragmentStart = cursor
            }
            cursor += 1
        }

        let pathEnd: Int
        if queryStart != -1 {
            pathEnd = queryStart
        } else if fragmentStart != -1 {
            pathEnd = fragmentStart
        } else {
            pathEnd = count
        }

        let rawPath: String
        var dedupPathEnd = pathEnd
        while dedupPathEnd - pathStart > 1 && bytes[dedupPathEnd - 1] == 0x2F {
            dedupPathEnd -= 1
        }
        if pathEnd > pathStart {
            rawPath = String(decoding: bytes[pathStart..<pathEnd], as: UTF8.self)
        } else {
            rawPath = ""
        }

        let dedupPath: String
        if dedupPathEnd > pathStart {
            if dedupPathEnd - pathStart == 1 && bytes[pathStart] == 0x2F {
                dedupPath = ""
            } else {
                dedupPath = String(decoding: bytes[pathStart..<dedupPathEnd], as: UTF8.self)
            }
        } else {
            dedupPath = ""
        }

        let querySuffix: String
        if queryStart != -1 {
            let queryEnd = (fragmentStart != -1) ? fragmentStart : count
            querySuffix = String(decoding: bytes[queryStart..<queryEnd], as: UTF8.self)
        } else {
            querySuffix = ""
        }

        let dedupKey = "\(scheme)://\(host)\(portSuffix)\(dedupPath)\(querySuffix)"
        return FastParsedHttpURL(
            canonicalURL: trimmed,
            host: host,
            bareHost: bareHost,
            rawPath: rawPath,
            dedupKey: dedupKey
        )
    }

    private nonisolated static func makeSearchSuggestion(
        for trimmedQuery: String,
        isIncognito: Bool,
        context: AsyncQueryContext
    ) -> OmniboxSuggestionItem {
        if let matched = matchCustomSearchEngine(for: trimmedQuery, customEngines: context.customSearchEngines),
           let customURL = matched.entry.searchURL(for: matched.query)
        {
            let engineName = matched.entry.name.isEmpty ? matched.entry.keyword : matched.entry.name
            return OmniboxSuggestionItem(
                id: "search:custom:\(matched.entry.keyword):\(matched.query)",
                kind: .search,
                title: matched.query,
                subtitle: "使用 \(engineName) 搜尋",
                url: customURL,
                tabID: nil,
                score: TierBaseScore.search
            )
        }

        let activeEngine = isIncognito ? context.selectedPrivateSearchEngine : context.selectedSearchEngine
        let searchURL = activeEngine.searchURL(for: trimmedQuery)
        let modeSuffix = isIncognito ? "（無痕搜尋）" : ""
        return OmniboxSuggestionItem(
            id: "search:\(activeEngine.rawValue):\(isIncognito ? "private" : "normal"):\(trimmedQuery)",
            kind: .search,
            title: trimmedQuery,
            subtitle: "使用 \(activeEngine.displayName) 搜尋\(modeSuffix)",
            url: searchURL,
            tabID: nil,
            score: TierBaseScore.search
        )
    }

    private nonisolated static func matchCustomSearchEngine(
        for rawInput: String,
        customEngines: [CustomSearchEngineEntry]
    ) -> (entry: CustomSearchEngineEntry, query: String)? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let firstWhitespace = trimmed.firstIndex(where: { $0.isWhitespace })
        else {
            return nil
        }
        let keywordToken = CustomSearchEngineEntry.normalizeKeyword(String(trimmed[..<firstWhitespace]))
        guard !keywordToken.isEmpty else { return nil }
        let remainder = trimmed[firstWhitespace...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remainder.isEmpty else { return nil }
        guard let match = customEngines.first(where: {
            $0.keyword == keywordToken && $0.isValid
        }) else {
            return nil
        }
        return (match, remainder)
    }

    private func persistCustomSearchEngines() {
        browserPrefs.saveCodable(customSearchEngines, forKey: Self.customSearchEnginesDefaultsKey)
    }

    private static func deduplicatedValidEntries(
        _ entries: [CustomSearchEngineEntry]
    ) -> [CustomSearchEngineEntry] {
        var result: [CustomSearchEngineEntry] = []
        var seenKeywords = Set<String>()
        for entry in entries {
            guard entry.isValid else { continue }
            if seenKeywords.insert(entry.keyword).inserted {
                result.append(entry)
            }
        }
        return result
    }

    private nonisolated static func normalizedDedupKey(
        components: URLComponents,
        scheme: String,
        host: String
    ) -> String {
        var portSuffix = ""
        if let port = components.port {
            let isDefault = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
            if !isDefault {
                portSuffix = ":\(port)"
            }
        }
        var path = components.percentEncodedPath
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        if path == "/" {
            path = ""
        }
        let querySuffix = components.percentEncodedQuery.map { "?\($0)" } ?? ""
        return "\(scheme)://\(host)\(portSuffix)\(path)\(querySuffix)"
    }

    /// Ultra-fast fold matching `.caseInsensitive`, `.diacriticInsensitive`, and `.widthInsensitive`.
    /// Pure-ASCII and pure-(ASCII + CJK Unified Ideographs U+4E00..U+9FFF) strings take a zero-ICU
    /// byte-level ASCII lowercase fast path (~25x faster than Foundation `NSString.folding`) with
    /// 100% bit-exact equivalence; any string containing Latin accents, fullwidth forms, Kana, Cyrillic,
    /// or other foldable non-ASCII characters falls back to Foundation `.folding`.
    private nonisolated static func foldForMatching(_ text: String) -> String {
        let canUseFastASCIIFold: Bool = text.utf8.withContiguousStorageIfAvailable { buf in
            let n = buf.count
            var i = 0
            while i < n {
                let b = buf[i]
                if b < 0x80 {
                    i &+= 1
                } else if b >= 0xE4 && b <= 0xE9 && (i &+ 2) < n {
                    // CJK Unified Ideographs U+4E00..U+9FFF: UTF-8 `E4 B8 80` .. `E9 BF BF`.
                    let b1 = buf[i &+ 1]
                    let b2 = buf[i &+ 2]
                    if (b == 0xE4 && b1 < 0xB8) || (b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 {
                        return false
                    }
                    i &+= 3
                } else {
                    return false
                }
            }
            return true
        } ?? false

        if canUseFastASCIIFold {
            return text.utf8.withContiguousStorageIfAvailable { buf in
                var start = 0
                var end = buf.count
                while start < end && isASCIIWhitespace(buf[start]) {
                    start &+= 1
                }
                while end > start && isASCIIWhitespace(buf[end &- 1]) {
                    end &-= 1
                }
                guard start < end else { return "" }
                var needsMutation = (start != 0 || end != buf.count)
                if !needsMutation {
                    var scan = start
                    while scan < end {
                        let b = buf[scan]
                        if b >= 0x41 && b <= 0x5A {
                            needsMutation = true
                            break
                        }
                        scan &+= 1
                    }
                }
                if !needsMutation {
                    return text
                }
                var out: [UInt8] = []
                out.reserveCapacity(end &- start)
                var idx = start
                while idx < end {
                    let b = buf[idx]
                    out.append((b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b)
                    idx &+= 1
                }
                return String(decoding: out, as: UTF8.self)
            } ?? text.trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    @inline(__always)
    private nonisolated static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0B || byte == 0x0C
    }

    /// Zero-allocation case-insensitive ASCII UTF-8 substring check using contiguous UTF-8 storage.
    /// Precondition: `foldedASCIINeedleBytes` is non-empty pure lowercase ASCII (`< 0x80`).
    private nonisolated static func asciiCaseInsensitiveContains(
        haystack: String,
        foldedASCIINeedleBytes nBytes: [UInt8]
    ) -> Bool {
        let nLen = nBytes.count
        guard nLen > 0 else { return false }
        let matchedViaBuffer: Bool? = haystack.utf8.withContiguousStorageIfAvailable { hBuf in
            let hCount = hBuf.count
            guard hCount >= nLen else { return false }
            let firstNeedle = nBytes[0]
            let limit = hCount - nLen
            var i = 0
            while i <= limit {
                let b0 = hBuf[i]
                let lb0 = (b0 >= 0x41 && b0 <= 0x5A) ? (b0 &+ 32) : b0
                if lb0 == firstNeedle {
                    var matched = true
                    var j = 1
                    while j < nLen {
                        let bj = hBuf[i &+ j]
                        let lbj = (bj >= 0x41 && bj <= 0x5A) ? (bj &+ 32) : bj
                        if lbj != nBytes[j] {
                            matched = false
                            break
                        }
                        j &+= 1
                    }
                    if matched {
                        return true
                    }
                }
                i &+= 1
            }
            return false
        }
        if let matchedViaBuffer {
            return matchedViaBuffer
        }
        // Fallback for non-contiguous bridged NSString storage.
        let hBytes = Array(haystack.utf8)
        guard hBytes.count >= nLen else { return false }
        let firstNeedle = nBytes[0]
        let limit = hBytes.count - nLen
        var i = 0
        while i <= limit {
            let b0 = hBytes[i]
            let lb0 = (b0 >= 0x41 && b0 <= 0x5A) ? (b0 &+ 32) : b0
            if lb0 == firstNeedle {
                var matched = true
                var j = 1
                while j < nLen {
                    let bj = hBytes[i &+ j]
                    let lbj = (bj >= 0x41 && bj <= 0x5A) ? (bj &+ 32) : bj
                    if lbj != nBytes[j] {
                        matched = false
                        break
                    }
                    j &+= 1
                }
                if matched {
                    return true
                }
            }
            i &+= 1
        }
        return false
    }

    @inline(__always)
    private nonisolated static func isPureASCII(_ text: String) -> Bool {
        if let result = text.utf8.withContiguousStorageIfAvailable({ buf in
            for i in 0..<buf.count where buf[i] >= 0x80 {
                return false
            }
            return true
        }) {
            return result
        }
        for byte in text.utf8 where byte >= 0x80 {
            return false
        }
        return true
    }

    /// Returns `true` if `text` contains non-ASCII UTF-8 sequences that could fold into ASCII
    /// under `.caseInsensitive`/`.diacriticInsensitive`/`.widthInsensitive` (Latin-1/Extended
    /// `0xC2..0xDF`, Latin Extended Additional `0xE1`, or Fullwidth ASCII `0xEF 0xBC/0xBD`).
    /// Pure CJK ideographs (`0xE4..0xE9`) return `false`, eliminating tens of thousands of
    /// redundant ICU `NSString.folding` calls when typing ASCII queries against Chinese titles.
    @inline(__always)
    private nonisolated static func mayFoldNonASCIIToASCII(_ text: String) -> Bool {
        if let result = text.utf8.withContiguousStorageIfAvailable({ buf in
            let n = buf.count
            var i = 0
            while i < n {
                let b = buf[i]
                if b >= 0x80 {
                    if (b >= 0xC2 && b <= 0xDF) || b == 0xE1 {
                        return true
                    }
                    if b == 0xEF, i &+ 1 < n {
                        let b1 = buf[i &+ 1]
                        if b1 == 0xBC || b1 == 0xBD {
                            return true
                        }
                    }
                }
                i &+= 1
            }
            return false
        }) {
            return result
        }
        return true
    }

    /// Zero-allocation exact UTF-8 byte substring check for pre-folded strings (bypasses Swift's
    /// Unicode grapheme-cluster normalization loop in `String.contains`, ~15-30x faster).
    private nonisolated static func utf8ContainsExact(
        haystack: String,
        needleBytes nBytes: [UInt8]
    ) -> Bool {
        let nLen = nBytes.count
        guard nLen > 0 else { return false }
        if let matched = haystack.utf8.withContiguousStorageIfAvailable({ hBuf in
            let hCount = hBuf.count
            guard hCount >= nLen else { return false }
            let first = nBytes[0]
            let limit = hCount - nLen
            var i = 0
            while i <= limit {
                if hBuf[i] == first {
                    var ok = true
                    var j = 1
                    while j < nLen {
                        if hBuf[i &+ j] != nBytes[j] {
                            ok = false
                            break
                        }
                        j &+= 1
                    }
                    if ok {
                        return true
                    }
                }
                i &+= 1
            }
            return false
        }) {
            return matched
        }
        return haystack.contains(String(decoding: nBytes, as: UTF8.self))
    }

    /// Zero-allocation exact UTF-8 byte prefix check for pre-folded strings.
    @inline(__always)
    private nonisolated static func utf8HasPrefixExact(
        haystack: String,
        prefixBytes pBytes: [UInt8]
    ) -> Bool {
        let pLen = pBytes.count
        guard pLen > 0 else { return true }
        if let matched = haystack.utf8.withContiguousStorageIfAvailable({ hBuf in
            guard hBuf.count >= pLen else { return false }
            for i in 0..<pLen where hBuf[i] != pBytes[i] {
                return false
            }
            return true
        }) {
            return matched
        }
        return haystack.hasPrefix(String(decoding: pBytes, as: UTF8.self))
    }

    /// Precomputed token descriptors avoiding repeated UTF-8 array allocations across 35,000+ entries.
    private struct PreparedQueryToken: Sendable {
        let token: String
        let isPureASCII: Bool
        let utf8Bytes: [UInt8]
    }

    private nonisolated static func prepareQueryTokens(_ queryTokens: [String]) -> [PreparedQueryToken] {
        queryTokens.map { token in
            let ascii = isPureASCII(token)
            return PreparedQueryToken(
                token: token,
                isPureASCII: ascii,
                utf8Bytes: Array(token.utf8)
            )
        }
    }

    /// Zero-false-negative fast pre-filter rejecting non-matching candidates BEFORE expensive
    /// `URLComponents` parsing and Zero-AI policy checks.
    private nonisolated static func fastCandidateMightMatch(
        preparedTokens: [PreparedQueryToken],
        rawTitle: String,
        rawURL: String
    ) -> Bool {
        // Single-token query (common case while typing): fast path checks URL and title directly.
        if preparedTokens.count == 1 {
            let pt = preparedTokens[0]
            if pt.isPureASCII {
                if !mayFoldNonASCIIToASCII(rawURL) {
                    if asciiCaseInsensitiveContains(haystack: rawURL, foldedASCIINeedleBytes: pt.utf8Bytes) {
                        return true
                    }
                } else if utf8ContainsExact(haystack: foldForMatching(rawURL), needleBytes: pt.utf8Bytes) {
                    return true
                }
                if !mayFoldNonASCIIToASCII(rawTitle) {
                    return asciiCaseInsensitiveContains(haystack: rawTitle, foldedASCIINeedleBytes: pt.utf8Bytes)
                }
                return utf8ContainsExact(haystack: foldForMatching(rawTitle), needleBytes: pt.utf8Bytes)
            } else {
                // Non-ASCII query (e.g. CJK): pure-ASCII strings can never fold to non-ASCII characters.
                if !isPureASCII(rawTitle) && utf8ContainsExact(haystack: foldForMatching(rawTitle), needleBytes: pt.utf8Bytes) {
                    return true
                }
                if !isPureASCII(rawURL) && utf8ContainsExact(haystack: foldForMatching(rawURL), needleBytes: pt.utf8Bytes) {
                    return true
                }
                return false
            }
        }

        // Multi-token query: every token must appear in either title or URL.
        let urlPureASCII = isPureASCII(rawURL)
        let titlePureASCII = isPureASCII(rawTitle)
        let urlMayFoldToASCII = !urlPureASCII && mayFoldNonASCIIToASCII(rawURL)
        let titleMayFoldToASCII = !titlePureASCII && mayFoldNonASCIIToASCII(rawTitle)
        var cachedFoldedTitle: String?
        var cachedFoldedURL: String?

        for pt in preparedTokens {
            var matched = false

            if pt.isPureASCII && !urlMayFoldToASCII {
                matched = asciiCaseInsensitiveContains(haystack: rawURL, foldedASCIINeedleBytes: pt.utf8Bytes)
            } else if !urlPureASCII || pt.isPureASCII {
                let fURL = cachedFoldedURL ?? {
                    let computed = foldForMatching(rawURL)
                    cachedFoldedURL = computed
                    return computed
                }()
                matched = utf8ContainsExact(haystack: fURL, needleBytes: pt.utf8Bytes)
            }

            if !matched {
                if pt.isPureASCII && !titleMayFoldToASCII {
                    matched = asciiCaseInsensitiveContains(haystack: rawTitle, foldedASCIINeedleBytes: pt.utf8Bytes)
                } else if !titlePureASCII || pt.isPureASCII {
                    let fTitle = cachedFoldedTitle ?? {
                        let computed = foldForMatching(rawTitle)
                        cachedFoldedTitle = computed
                        return computed
                    }()
                    matched = utf8ContainsExact(haystack: fTitle, needleBytes: pt.utf8Bytes)
                }
            }

            if !matched {
                return false
            }
        }
        return true
    }

    private nonisolated static func cleanDisplayTitle(_ title: String, fallbackHost: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallbackHost : trimmed
    }

    private nonisolated static func computeMatchBoost(
        foldedQuery: String,
        queryTokens: [String],
        title: String,
        host: String,
        bareHost: String,
        url: String,
        exactBoost: Double,
        prefixBoost: Double,
        containsBoost: Double,
        urlPathBoost: Double
    ) -> Double? {
        computeMatchBoostPreFolded(
            foldedQuery: foldedQuery,
            foldedQueryBytes: Array(foldedQuery.utf8),
            preparedTokens: prepareQueryTokens(queryTokens),
            foldedTitle: foldForMatching(title),
            foldedHost: foldForMatching(host),
            foldedBareHost: foldForMatching(bareHost),
            foldedURL: foldForMatching(url),
            exactBoost: exactBoost,
            prefixBoost: prefixBoost,
            containsBoost: containsBoost,
            urlPathBoost: urlPathBoost
        )
    }

    private nonisolated static func computeMatchBoostPreFolded(
        foldedQuery: String,
        foldedQueryBytes: [UInt8],
        preparedTokens: [PreparedQueryToken],
        foldedTitle: String,
        foldedHost: String,
        foldedBareHost: String,
        foldedURL: String,
        exactBoost: Double,
        prefixBoost: Double,
        containsBoost: Double,
        urlPathBoost: Double
    ) -> Double? {
        // Fast rejection for single-token queries: if neither URL nor title contains the query bytes,
        // skip all prefix/host checks immediately in one contiguous byte scan.
        let inURL = utf8ContainsExact(haystack: foldedURL, needleBytes: foldedQueryBytes)
        let inTitle = utf8ContainsExact(haystack: foldedTitle, needleBytes: foldedQueryBytes)

        if inURL || inTitle {
            // Exact title or host match
            if foldedTitle == foldedQuery || foldedHost == foldedQuery || foldedBareHost == foldedQuery {
                return exactBoost
            }

            // Prefix match on title or domain (highest priority within each tier)
            if (inTitle && utf8HasPrefixExact(haystack: foldedTitle, prefixBytes: foldedQueryBytes))
                || (inURL && (utf8HasPrefixExact(haystack: foldedBareHost, prefixBytes: foldedQueryBytes)
                    || utf8HasPrefixExact(haystack: foldedHost, prefixBytes: foldedQueryBytes)))
            {
                return prefixBoost
            }

            // Direct substring match on title or host
            if inTitle
                || utf8ContainsExact(haystack: foldedBareHost, needleBytes: foldedQueryBytes)
                || utf8ContainsExact(haystack: foldedHost, needleBytes: foldedQueryBytes)
            {
                return containsBoost
            }

            // Direct substring match anywhere in the URL
            return urlPathBoost
        }

        // Multi-token match (all whitespace-separated tokens appear across title or URL)
        if preparedTokens.count > 1 {
            for pt in preparedTokens {
                if !utf8ContainsExact(haystack: foldedTitle, needleBytes: pt.utf8Bytes)
                    && !utf8ContainsExact(haystack: foldedURL, needleBytes: pt.utf8Bytes)
                {
                    return nil
                }
            }
            return containsBoost * 0.85
        }

        return nil
    }

    private nonisolated static func recencyBoost(for lastVisitedAt: Date?, now: Date) -> Double {
        guard let lastVisitedAt else { return 0.0 }
        let ageHours = max(0.0, now.timeIntervalSince(lastVisitedAt) / 3600.0)
        if ageHours <= 24.0 {
            return 45.0
        }
        if ageHours <= 24.0 * 7.0 {
            return 28.0
        }
        if ageHours <= 24.0 * 30.0 {
            return 12.0
        }
        return 0.0
    }
}

/// Non-isolated RAII wrapper removing `NotificationCenter` observers cleanly under Swift 6 concurrency.
private final class SearchOmniboxNotificationObserverBox: @unchecked Sendable {
    private let lock = NSLock()
    private let center: NotificationCenter
    private var tokens: [NSObjectProtocol] = []

    init(center: NotificationCenter = .default) {
        self.center = center
    }

    func add(_ token: NSObjectProtocol) {
        lock.lock()
        tokens.append(token)
        lock.unlock()
    }

    deinit {
        lock.lock()
        let current = tokens
        tokens.removeAll()
        lock.unlock()
        for token in current {
            center.removeObserver(token)
        }
    }
}
