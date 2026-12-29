import Combine
import Foundation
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
    public func suggestions(
        for query: String,
        bookmarks: [ImportedBookmark],
        history: [ImportedHistoryEntry],
        openTabs: [(id: UUID, title: String, url: String)],
        isIncognito: Bool,
        limit: Int = 6
    ) -> [OmniboxSuggestionItem] {
        guard showOmniboxSuggestions else {
            return []
        }

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty, limit > 0 else {
            return []
        }

        let foldedQuery = Self.foldForMatching(trimmedQuery)
        let queryTokens = foldedQuery
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !queryTokens.isEmpty else {
            return []
        }

        let effectivePolicy = securityPolicyProvider?() ?? .safeDefault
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
            guard let validated = validateSuggestibleURL(tab.url, policy: effectivePolicy) else {
                continue
            }
            guard let matchBoost = Self.computeMatchBoost(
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

            let displayTitle = Self.cleanDisplayTitle(tab.title, fallbackHost: validated.bareHost)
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
            guard let validated = validateSuggestibleURL(bookmark.url, policy: effectivePolicy) else {
                continue
            }
            guard let matchBoost = Self.computeMatchBoost(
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

            let displayTitle = Self.cleanDisplayTitle(bookmark.title, fallbackHost: validated.bareHost)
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
        if !isIncognito {
            let now = Date()
            for entry in history {
                guard let validated = validateSuggestibleURL(entry.url, policy: effectivePolicy) else {
                    continue
                }
                guard let matchBoost = Self.computeMatchBoost(
                    foldedQuery: foldedQuery,
                    queryTokens: queryTokens,
                    title: entry.title,
                    host: validated.host,
                    bareHost: validated.bareHost,
                    url: validated.canonicalURL,
                    exactBoost: 180.0,
                    prefixBoost: 140.0,
                    containsBoost: 80.0,
                    urlPathBoost: 50.0
                ) else {
                    continue
                }

                let visits = max(1, entry.visitCount)
                let frequencyBoost = min(320.0, log2(Double(visits) + 1.0) * 45.0)
                let recencyBoost = Self.recencyBoost(for: entry.lastVisitedAt, now: now)
                let displayTitle = Self.cleanDisplayTitle(entry.title, fallbackHost: validated.bareHost)

                let item = OmniboxSuggestionItem(
                    id: "history:\(validated.dedupKey)",
                    kind: .history,
                    title: displayTitle,
                    subtitle: validated.canonicalURL,
                    url: validated.canonicalURL,
                    tabID: nil,
                    score: TierBaseScore.history + matchBoost + frequencyBoost + recencyBoost
                )
                recordCandidate(item, normalizedKey: validated.dedupKey)
            }
        }

        // 4. Current Default Search Engine (or matched Custom Keyword Shortcut) fallback suggestion
        let searchSuggestion = makeSearchSuggestion(for: trimmedQuery, isIncognito: isIncognito)

        var ranked = Array(bestByNormalizedURL.values)
        ranked.append(searchSuggestion)

        ranked.sort { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            let titleCmp = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
            if titleCmp != .orderedSame {
                return titleCmp == .orderedAscending
            }
            return lhs.url < rhs.url
        }

        if ranked.count > limit {
            return Array(ranked.prefix(limit))
        }
        return ranked
    }

    /// Convenience overload sourcing bookmarks and history directly from `BookmarkHistoryStore`.
    /// In incognito mode, history from `store` is never passed into the ranking engine.
    public func suggestions(
        for query: String,
        store: BookmarkHistoryStore,
        openTabs: [(id: UUID, title: String, url: String)],
        isIncognito: Bool,
        limit: Int = 6
    ) -> [OmniboxSuggestionItem] {
        guard showOmniboxSuggestions else {
            return []
        }
        let snapshot = store.snapshot()
        return suggestions(
            for: query,
            bookmarks: snapshot.bookmarks,
            history: isIncognito ? [] : snapshot.history,
            openTabs: openTabs,
            isIncognito: isIncognito,
            limit: limit
        )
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

    private struct ValidatedSuggestibleURL {
        let canonicalURL: String
        let host: String
        let bareHost: String
        let dedupKey: String
    }

    private func validateSuggestibleURL(
        _ rawURL: String,
        policy: SecurityPolicyConfig
    ) -> ValidatedSuggestibleURL? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        for scalar in trimmed.unicodeScalars {
            if scalar.value == 0 || scalar.value < 0x20 || scalar.value == 0x7F || scalar == "\\" {
                return nil
            }
        }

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
        guard !zeroAiEvaluator.isBlocked(url: trimmed, policy: policy),
              !zeroAiEvaluator.isBlocked(url: canonicalURL, policy: policy)
        else {
            return nil
        }

        let host = rawHost.lowercased()
        let bareHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let dedupKey = Self.normalizedDedupKey(components: components, scheme: scheme, host: host)

        return ValidatedSuggestibleURL(
            canonicalURL: canonicalURL,
            host: host,
            bareHost: bareHost,
            dedupKey: dedupKey
        )
    }

    private func makeSearchSuggestion(
        for trimmedQuery: String,
        isIncognito: Bool
    ) -> OmniboxSuggestionItem {
        if let matched = matchedCustomSearchEngine(for: trimmedQuery),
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

        let activeEngine = activeSearchEngine(isIncognito: isIncognito)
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

    private static func normalizedDedupKey(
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

    private static func foldForMatching(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    private static func cleanDisplayTitle(_ title: String, fallbackHost: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallbackHost : trimmed
    }

    private static func computeMatchBoost(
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
        let foldedTitle = foldForMatching(title)
        let foldedHost = foldForMatching(host)
        let foldedBareHost = foldForMatching(bareHost)
        let foldedURL = foldForMatching(url)

        // Exact title or host match
        if foldedTitle == foldedQuery || foldedHost == foldedQuery || foldedBareHost == foldedQuery {
            return exactBoost
        }

        // Prefix match on title or domain (highest priority within each tier)
        if foldedTitle.hasPrefix(foldedQuery)
            || foldedBareHost.hasPrefix(foldedQuery)
            || foldedHost.hasPrefix(foldedQuery)
        {
            return prefixBoost
        }

        // Direct substring match on title or host
        if foldedTitle.contains(foldedQuery)
            || foldedBareHost.contains(foldedQuery)
            || foldedHost.contains(foldedQuery)
        {
            return containsBoost
        }

        // Direct substring match anywhere in the URL
        if foldedURL.contains(foldedQuery) {
            return urlPathBoost
        }

        // Multi-token match (all whitespace-separated tokens appear across title or URL)
        if queryTokens.count > 1 {
            let combined = "\(foldedTitle) \(foldedBareHost) \(foldedURL)"
            if queryTokens.allSatisfy({ combined.contains($0) }) {
                return containsBoost * 0.85
            }
        }

        return nil
    }

    private static func recencyBoost(for lastVisitedAt: Date?, now: Date) -> Double {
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
