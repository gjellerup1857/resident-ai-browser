import Foundation

/// User-selectable default search engine for Project Prism's smart Omnibox.
public enum SearchEnginePreference: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case google
    case duckDuckGo
    case bing

    public static let userDefaultsKey = "com.projectprism.browser.defaultSearchEngine"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .google:
            return "Google"
        case .duckDuckGo:
            return "DuckDuckGo"
        case .bing:
            return "Bing"
        }
    }

    /// Constructs a safely URL-encoded search URL for the given query.
    public func searchURL(for query: String) -> String {
        var components = URLComponents()
        components.scheme = "https"
        switch self {
        case .google:
            components.host = "www.google.com"
            components.path = "/search"
            components.queryItems = [URLQueryItem(name: "q", value: query)]
            return components.url?.absoluteString ?? "https://www.google.com/search"
        case .duckDuckGo:
            components.host = "duckduckgo.com"
            components.path = "/"
            components.queryItems = [URLQueryItem(name: "q", value: query)]
            return components.url?.absoluteString ?? "https://duckduckgo.com/"
        case .bing:
            components.host = "www.bing.com"
            components.path = "/search"
            components.queryItems = [URLQueryItem(name: "q", value: query)]
            return components.url?.absoluteString ?? "https://www.bing.com/search"
        }
    }

    /// Loads the persisted search engine preference from `store`, defaulting to `.google`.
    public static func load(from store: UserDefaults? = .standard) -> SearchEnginePreference {
        guard let raw = store?.string(forKey: userDefaultsKey),
              let parsed = SearchEnginePreference(rawValue: raw)
        else {
            return .google
        }
        return parsed
    }

    /// Persists this search engine preference to `store`.
    public func save(to store: UserDefaults? = .standard) {
        store?.set(rawValue, forKey: Self.userDefaultsKey)
    }
}

/// Cross-window broadcast channel synchronizing default search engine changes immediately across all windows.
public enum SearchEnginePreferenceBroadcast {
    public static let didChangeNotification = Notification.Name(
        "com.projectprism.browser.defaultSearchEngineDidChange"
    )
    public static let engineRawValueUserInfoKey = "engineRawValue"

    public static func postDidChange(
        _ engine: SearchEnginePreference,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeNotification,
            object: nil,
            userInfo: [engineRawValueUserInfoKey: engine.rawValue]
        )
    }
}

/// Cross-window broadcast channel notifying browser windows when bookmarks or history change (e.g. after migration).
public enum BookmarkHistoryBroadcast {
    public static let didChangeNotification = Notification.Name(
        "com.projectprism.browser.bookmarkHistoryDidChange"
    )
    public static let sourceStoreIDUserInfoKey = "sourceStoreID"

    public static func postDidChange(
        center: NotificationCenter = .default,
        sourceStoreID: UInt? = nil
    ) {
        if let sourceStoreID {
            center.post(
                name: didChangeNotification,
                object: nil,
                userInfo: [sourceStoreIDUserInfoKey: sourceStoreID]
            )
        } else {
            center.post(name: didChangeNotification, object: nil)
        }
    }
}

/// Smart address bar parser and origin normalizer for Project Prism.
public enum AddressBarInputResolver: Sendable {
    public static let newTabURL = "prism://newtab"
    public static let settingsBaseURL = "prism://settings"
    public static let historyURL = "prism://history"
    public static let bookmarksURL = "prism://bookmarks"
    public static let downloadsURL = "prism://downloads"
    public static let defaultHomeURL = "prism://newtab"
    public static let blankURL = "about:blank"

    /// Returns whether `urlString` points to a supported native internal Prism page
    /// (`prism://newtab`, `prism://settings[...]`, `prism://history`, `prism://bookmarks`, or `prism://downloads`).
    public static func isInternalPageURL(_ urlString: String) -> Bool {
        isNewTabURL(urlString)
            || isSettingsURL(urlString)
            || isHistoryURL(urlString)
            || isBookmarksURL(urlString)
            || isDownloadsURL(urlString)
    }

    /// Returns whether `urlString` targets the native New Tab Dashboard (`prism://newtab`).
    public static func isNewTabURL(_ urlString: String) -> Bool {
        let lower = urlString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == newTabURL || lower == "\(newTabURL)/"
    }

    /// Returns whether `urlString` targets the native Settings page (`prism://settings` or `prism://settings/<validSlug>`).
    public static func isSettingsURL(_ urlString: String) -> Bool {
        settingsSectionSlug(for: urlString) != nil
    }

    /// Returns whether `urlString` targets the native History management page (`prism://history`).
    public static func isHistoryURL(_ urlString: String) -> Bool {
        let lower = urlString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == historyURL || lower == "\(historyURL)/"
    }

    /// Returns whether `urlString` targets the native Bookmarks Manager page (`prism://bookmarks`).
    public static func isBookmarksURL(_ urlString: String) -> Bool {
        let lower = urlString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == bookmarksURL || lower == "\(bookmarksURL)/"
    }

    /// Returns whether `urlString` targets the native Downloads management page (`prism://downloads`).
    public static func isDownloadsURL(_ urlString: String) -> Bool {
        let lower = urlString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == downloadsURL || lower == "\(downloadsURL)/"
    }

    /// Returns whether `urlString` is a strictly validated Chrome extension resource URL
    /// (`chrome-extension://<32-char [a-p] id>/<safe-relative-path>`), rejecting path traversal,
    /// backslashes, NUL bytes, control characters, and malformed extension IDs.
    public static func isChromeExtensionURL(_ urlString: String) -> Bool {
        canonicalChromeExtensionURL(urlString) != nil
    }

    /// Returns whether `urlString` is a strictly validated `view-source:http(s)://...` URL,
    /// rejecting nested `view-source:`, dangerous schemes (`file:`, `javascript:`, `data:`,
    /// `vbscript:`, `prism:`, `chrome:`), NUL bytes, whitespace, and control characters.
    public static func isViewSourceURL(_ urlString: String) -> Bool {
        canonicalViewSourceURL(urlString) != nil
    }

    private static func canonicalViewSourceURL(_ urlString: String) -> String? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        for scalar in trimmed.unicodeScalars {
            if scalar.value == 0 || scalar.value < 0x20 || scalar.value == 0x7F {
                return nil
            }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return nil
            }
        }

        let prefix = "view-source:"
        guard trimmed.count > prefix.count,
              trimmed.prefix(prefix.count).lowercased() == prefix
        else {
            return nil
        }

        let targetRaw = String(trimmed.dropFirst(prefix.count))
        let targetLower = targetRaw.lowercased()
        guard targetLower.hasPrefix("http://") || targetLower.hasPrefix("https://") else {
            return nil
        }
        guard let targetURL = URL(string: targetRaw),
              let scheme = targetURL.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = targetURL.host,
              !host.isEmpty
        else {
            return nil
        }
        return "view-source:\(targetURL.absoluteString)"
    }

    private static func canonicalChromeExtensionURL(_ urlString: String) -> String? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Reject NUL, backslash, whitespace, and ASCII control characters anywhere in the URL.
        for scalar in trimmed.unicodeScalars {
            if scalar.value == 0 || scalar.value < 0x20 || scalar.value == 0x7F || scalar == "\\" {
                return nil
            }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return nil
            }
        }

        let schemePrefix = "chrome-extension://"
        guard trimmed.count > schemePrefix.count,
              trimmed.prefix(schemePrefix.count).lowercased() == schemePrefix
        else {
            return nil
        }

        let remainder = trimmed.dropFirst(schemePrefix.count)
        guard let slashIndex = remainder.firstIndex(of: "/") else {
            return nil
        }

        let rawID = remainder[..<slashIndex]
        guard rawID.count == 32 else { return nil }
        var normalizedID = ""
        normalizedID.reserveCapacity(32)
        for scalar in rawID.unicodeScalars {
            let v = scalar.value
            if v >= 97 && v <= 112 { // 'a'...'p'
                normalizedID.unicodeScalars.append(scalar)
            } else if v >= 65 && v <= 80 { // 'A'...'P'
                normalizedID.unicodeScalars.append(UnicodeScalar(v + 32)!)
            } else {
                return nil
            }
        }

        let pathAndTail = remainder[slashIndex...]
        let tailBreakIndex = pathAndTail.firstIndex(where: { $0 == "?" || $0 == "#" }) ?? pathAndTail.endIndex
        let pathOnly = String(pathAndTail[..<tailBreakIndex])
        guard pathOnly.hasPrefix("/"), pathOnly.count > 1 else {
            return nil
        }

        // Reject raw or multi-encoded traversal / backslash / NUL patterns in the path component.
        let lowerPath = pathOnly.lowercased()
        if lowerPath.contains("%00") || lowerPath.contains("%5c") {
            return nil
        }

        var checkLayers: [String] = [pathOnly]
        var decoded = pathOnly
        for _ in 0..<2 {
            guard let next = decoded.removingPercentEncoding else {
                return nil
            }
            if next == decoded {
                break
            }
            checkLayers.append(next)
            decoded = next
        }

        for layer in checkLayers {
            for scalar in layer.unicodeScalars {
                if scalar.value == 0 || scalar.value < 0x20 || scalar.value == 0x7F || scalar == "\\" {
                    return nil
                }
            }
            let segments = layer.split(separator: "/", omittingEmptySubsequences: false)
            // Leading slash yields an empty first segment; require at least one non-empty safe segment
            // and reject any "." or ".." traversal segment.
            var hasNonEmptySegment = false
            for (idx, seg) in segments.enumerated() {
                if seg.isEmpty {
                    // Leading "/" is index 0; allow single trailing "/" only if another segment exists,
                    // reject empty interior segments like "//".
                    if idx > 0 && idx < segments.count - 1 {
                        return nil
                    }
                    continue
                }
                if seg == "." || seg == ".." {
                    return nil
                }
                hasNonEmptySegment = true
            }
            guard hasNonEmptySegment else {
                return nil
            }
        }

        let canonical = "chrome-extension://\(normalizedID)\(pathAndTail)"
        guard let parsed = URL(string: canonical),
              parsed.scheme?.lowercased() == "chrome-extension",
              parsed.host?.lowercased() == normalizedID
        else {
            return nil
        }
        return canonical
    }

    /// Extracts the normalized lowercase section slug from a `prism://settings` URL.
    /// - `"prism://settings"` or `"prism://settings/"` -> `""`
    /// - `"prism://settings/appearance"` -> `"appearance"`
    /// - `"prism://settings/getStarted"` -> `"getstarted"`
    /// - Any non-settings URL, multi-segment path, query/fragment, or invalid slug -> `nil`
    public static func settingsSectionSlug(for urlString: String) -> String? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard lower.hasPrefix(settingsBaseURL) else {
            return nil
        }

        let remainder = lower.dropFirst(settingsBaseURL.count)
        if remainder.isEmpty || remainder == "/" {
            return ""
        }

        guard remainder.first == "/" else {
            return nil
        }

        var slugSlice = remainder.dropFirst()
        if slugSlice.last == "/" {
            slugSlice = slugSlice.dropLast()
        }

        guard !slugSlice.isEmpty else {
            return nil
        }

        let isValidSlug = slugSlice.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-")
        }
        return isValidSlug ? String(slugSlice) : nil
    }

    /// Resolves raw user input from the address bar into a safe navigable URL string.
    /// - Recognizes safe native internal routes (`prism://newtab` and `prism://settings[/<validSlug>]`).
    /// - Rejects dangerous executable schemes (`javascript:`, `data:`, `vbscript:`, `file:`) by converting them to a search query.
    /// - Auto-completes `https://` for bare domains and `http://` for local loopback addresses.
    /// - Converts free-text queries (including CJK/Chinese terms) into the configured search engine URL (Google by default).
    public static func resolve(
        _ rawInput: String,
        searchEngine: SearchEnginePreference = .google
    ) -> String {
        resolve(rawInput, searchURL: { searchEngine.searchURL(for: $0) })
    }

    /// Resolves raw user input using any of the 8 Brave-aligned `ExtendedSearchEngine` choices
    /// (Google, DuckDuckGo, Brave Search, Bing, Yahoo, Ecosia, Kagi, Startpage).
    public static func resolve(
        _ rawInput: String,
        extendedSearchEngine: ExtendedSearchEngine
    ) -> String {
        resolve(rawInput, searchURL: { extendedSearchEngine.searchURL(for: $0) })
    }

    private static func resolve(
        _ rawInput: String,
        searchURL: (String) -> String
    ) -> String {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return blankURL
        }

        if trimmed.caseInsensitiveCompare(blankURL) == .orderedSame {
            return blankURL
        }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("javascript:") || lower.hasPrefix("data:") || lower.hasPrefix("vbscript:") || lower.hasPrefix("file:") {
            return searchURL(trimmed)
        }

        if let canonicalExtensionURL = canonicalChromeExtensionURL(trimmed) {
            return canonicalExtensionURL
        }

        if let canonicalViewSource = canonicalViewSourceURL(trimmed) {
            return canonicalViewSource
        }

        if isNewTabURL(trimmed) {
            return newTabURL
        }

        if isHistoryURL(trimmed) {
            return historyURL
        }

        if isBookmarksURL(trimmed) {
            return bookmarksURL
        }

        if isDownloadsURL(trimmed) {
            return downloadsURL
        }

        if let slug = settingsSectionSlug(for: trimmed) {
            if slug.isEmpty {
                return settingsBaseURL
            }
            if slug == "getstarted" || slug == "get-started" {
                return "\(settingsBaseURL)/getStarted"
            }
            return "\(settingsBaseURL)/\(slug)"
        }

        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            if let url = URL(string: trimmed), url.host != nil {
                return url.absoluteString
            }
            return searchURL(trimmed)
        }

        // Bare host, domain, localhost, or IPv4 without whitespace.
        if !trimmed.contains(where: { $0.isWhitespace }) {
            let candidateHost = trimmed.split(separator: "/", maxSplits: 1).first.map(String.init) ?? trimmed
            if isLoopbackHost(candidateHost) {
                let candidate = "http://\(trimmed)"
                if let url = URL(string: candidate), url.host != nil {
                    return url.absoluteString
                }
            } else if looksLikeDomainOrIP(candidateHost) {
                let candidate = "https://\(trimmed)"
                if let url = URL(string: candidate), url.host != nil {
                    return url.absoluteString
                }
            }
        }

        return searchURL(trimmed)
    }

    /// Extracts canonical origin (`scheme://host[:port]`) for Prism Shields per-site policy lookups.
    public static func origin(for urlString: String) -> String {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            return "about:blank"
        }

        if let port = url.port {
            let isDefaultPort = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
            if !isDefaultPort {
                return "\(scheme)://\(host):\(port)"
            }
        }
        return "\(scheme)://\(host)"
    }

    /// Short display title derived from a URL before the page supplies a `<title>`.
    public static func displayTitle(for urlString: String) -> String {
        if isNewTabURL(urlString) {
            return "新分頁"
        }
        if isHistoryURL(urlString) {
            return "記錄"
        }
        if isBookmarksURL(urlString) {
            return "書籤管理員"
        }
        if isDownloadsURL(urlString) {
            return "下載"
        }
        if let canonicalExt = canonicalChromeExtensionURL(urlString) {
            let pathLower = URL(string: canonicalExt)?.path.lowercased() ?? ""
            if pathLower.contains("popup") {
                return "擴充功能彈窗"
            }
            if pathLower.contains("option") || pathLower.contains("setting") {
                return "擴充功能設定"
            }
            return "擴充功能"
        }
        if let canonicalViewSource = canonicalViewSourceURL(urlString) {
            let targetRaw = String(canonicalViewSource.dropFirst("view-source:".count))
            if let host = URL(string: targetRaw)?.host, !host.isEmpty {
                return "原始碼 - \(host)"
            }
            return "網頁原始碼"
        }
        if let slug = settingsSectionSlug(for: urlString) {
            switch slug {
            case "":
                return "設定"
            case "appearance":
                return "設定 - 外觀"
            case "content":
                return "設定 - 內容"
            case "search", "search_engine":
                return "設定 - 搜尋引擎"
            case "shields":
                return "設定 - 防護"
            case "security":
                return "設定 - 隱私權和安全性"
            case "migration", "getstarted", "get-started":
                return "設定 - 開始使用"
            case "extensions":
                return "設定 - 擴充功能"
            case "autofill":
                return "設定 - 自動填入和密碼"
            case "passwords":
                return "設定 - 密碼管理工具"
            case "payments":
                return "設定 - 付款方式"
            case "contactinfo", "contact-info", "addresses":
                return "設定 - 聯絡資訊"
            case "languages":
                return "設定 - 語言"
            case "downloads":
                return "設定 - 下載"
            case "accessibility":
                return "設定 - 無障礙設定"
            case "ora-ai", "ora_ai":
                return "設定 - Ora AI"
            case "ai", "ai_engines":
                return "設定 - AI 引擎與金鑰"
            case "mcp", "local_mcp":
                return "設定 - 本機 MCP"
            case "system":
                return "設定 - 系統"
            default:
                return "設定"
            }
        }
        if urlString.caseInsensitiveCompare(blankURL) == .orderedSame {
            return "New Tab"
        }
        if let url = URL(string: urlString), let host = url.host, !host.isEmpty {
            return host
        }
        return urlString
    }

    /// Returns whether the URL uses HTTPS transport encryption.
    /// Internal `prism://` pages return `false` so the chrome displays the brand shield badge instead.
    public static func isSecureTransport(_ urlString: String) -> Bool {
        guard let scheme = URL(string: urlString)?.scheme?.lowercased() else {
            return false
        }
        return scheme == "https"
    }

    private static func isLoopbackHost(_ hostPort: String) -> Bool {
        let host = hostPort.split(separator: ":", maxSplits: 1).first?.lowercased() ?? ""
        return host == "localhost" || host == "127.0.0.1" || host == "[::1]"
    }

    private static func looksLikeDomainOrIP(_ hostPort: String) -> Bool {
        let host = hostPort.split(separator: ":", maxSplits: 1).first.map(String.init) ?? hostPort
        guard host.contains("."), !host.hasPrefix("."), !host.hasSuffix(".") else {
            return false
        }
        let labels = host.split(separator: ".")
        guard labels.count >= 2, let tld = labels.last, tld.count >= 2 else {
            return false
        }
        return labels.allSatisfy { label in
            !label.isEmpty && label.allSatisfy { ch in
                ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-")
            }
        }
    }
}
