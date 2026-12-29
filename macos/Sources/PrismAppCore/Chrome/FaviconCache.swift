import AppKit
import Darwin
import Foundation

public extension Notification.Name {
    /// Posted on `@MainActor` whenever `FaviconCache` decodes and persists a real website favicon.
    /// `userInfo` carries `FaviconCache.pageURLUserInfoKey`, `FaviconCache.hostUserInfoKey`, and
    /// `FaviconCache.iconURLUserInfoKey`.
    static let prismFaviconDidUpdate = Notification.Name(
        "com.projectprism.browser.faviconDidUpdate"
    )
}

/// Lightweight, bounded, native AppKit favicon cache for `TabStripView` and `BookmarksBarView`
/// with optional on-disk persistence and multi-source real website favicon resolution.
///
/// Security & memory invariants:
/// - Only fetches `http://` and `https://` favicon URLs (strictly rejects `file:`, `data:`, `javascript:`, `vbscript:`).
/// - Rejects oversized payloads (> 256 KiB) and caps memory cache count to prevent bloat.
/// - HTML `<head>` fallback fetches at most 64 KiB using an ephemeral zero-cookie `URLSession`,
///   and blocks public pages from redirecting icon fetches to private/loopback hosts (SSRF defense).
/// - Never leaks local/loopback/private-network hostnames to third-party favicon lookup endpoints.
/// - Deduplicates concurrent requests for identical URLs and falls back cleanly to a crisp SF Symbol globe.
@MainActor
public final class FaviconCache {
    public typealias DataFetcher = @Sendable (URL) async throws -> Data

    public nonisolated static let pageURLUserInfoKey = "pageURL"
    public nonisolated static let hostUserInfoKey = "host"
    public nonisolated static let iconURLUserInfoKey = "iconURL"
    public nonisolated static let maxHtmlHeadProbeBytes = 64 * 1024

    public static let shared = FaviconCache(
        countLimit: 256,
        diskCacheDirectory: FaviconCache.defaultDiskCacheDirectory()
    )
    public nonisolated static let maxPayloadBytes = 256 * 1024
    private static let negativeCacheTTLSeconds: TimeInterval = 300

    /// Default crisp globe symbol displayed while a favicon is loading or unavailable.
    public static func defaultGlobeImage() -> NSImage {
        let base = NSImage(systemSymbolName: "globe", accessibilityDescription: "Website")
            ?? NSImage(size: NSSize(width: 14, height: 14))
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        let styled = base.withSymbolConfiguration(config) ?? base
        styled.isTemplate = true
        return styled
    }

    /// Default macOS Caches directory for persisted favicons.
    public nonisolated static func defaultDiskCacheDirectory() -> URL {
        let caches = FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return caches
            .appendingPathComponent("com.projectprism.browser.macos", isDirectory: true)
            .appendingPathComponent("favicons", isDirectory: true)
    }

    /// Canonical cache key for a bookmark/page URL.
    public nonisolated static func pageCacheKey(for pageURL: String) -> String {
        "page:\(MigrationURLSanitizer.normalizedKey(for: pageURL))"
    }

    /// Canonical cache key for a website hostname.
    public nonisolated static func hostCacheKey(forHost host: String) -> String {
        "host:\(host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
    }

    /// Deterministic ASCII-safe filename (128-bit dual FNV-1a hex + `.img`) preventing path traversal.
    public nonisolated static func diskCacheFileName(forKey key: String) -> String {
        var h1: UInt64 = 14_695_981_039_346_656_037
        var h2: UInt64 = 10_995_116_282_119_876_543
        for byte in key.utf8 {
            h1 ^= UInt64(byte)
            h1 &*= 1_099_511_628_211
            h2 ^= UInt64(byte &+ 0x5A)
            h2 &*= 636_413_622_384_679_3005
        }
        let hex1 = String(format: "%016llx", h1)
        let hex2 = String(format: "%016llx", h2)
        return "\(hex1)\(hex2).img"
    }

    /// Persists favicon bytes extracted off-main-actor during browser migration (`Brave`/`Chrome`/`Arc`
    /// `Favicons` SQLite DB) into `directory` with `0600` POSIX permissions.
    public nonisolated static func persistMigratedFavicons(
        byPageKey: [String: Data],
        byHost: [String: Data],
        into directory: URL
    ) {
        guard !byPageKey.isEmpty || !byHost.isEmpty else { return }
        ensureDirectoryExists(directory)

        for (normalizedPageKey, data) in byPageKey {
            guard !data.isEmpty, data.count <= maxPayloadBytes else { continue }
            writeRawBytes(data, forKey: "page:\(normalizedPageKey)", in: directory)
        }
        for (host, data) in byHost {
            guard !data.isEmpty, data.count <= maxPayloadBytes else { continue }
            writeRawBytes(data, forKey: hostCacheKey(forHost: host), in: directory)
        }
    }

    /// Builds ordered candidate `http`/`https` favicon URLs for a given web page URL.
    ///
    /// Order:
    /// 1. Explicit favicon URL from source browser metadata (if sanitized `http`/`https`).
    /// 2. Website origin `/favicon.ico`.
    /// 3. Google S2 high-DPI favicon service (`sz=64`) for public internet hosts only.
    /// 4. DuckDuckGo favicon service (`ip3/<host>.ico`) for public internet hosts only.
    public nonisolated static func candidateFaviconURLs(
        forPageURL pageURLString: String,
        explicitIconURL: String? = nil
    ) -> [URL] {
        guard let pageURL = sanitizedFaviconURL(from: pageURLString),
              let scheme = pageURL.scheme?.lowercased(),
              let host = pageURL.host?.lowercased(),
              !host.isEmpty
        else {
            return []
        }

        var candidates: [URL] = []
        var seen = Set<String>()

        func appendIfUnique(_ candidate: URL?) {
            guard let candidate else { return }
            let key = candidate.absoluteString
            if seen.insert(key).inserted {
                candidates.append(candidate)
            }
        }

        if let explicitIconURL, let parsedExplicit = sanitizedFaviconURL(from: explicitIconURL) {
            appendIfUnique(parsedExplicit)
        }

        var originFavicon = URLComponents()
        originFavicon.scheme = scheme
        originFavicon.host = host
        originFavicon.port = pageURL.port
        originFavicon.path = "/favicon.ico"
        appendIfUnique(originFavicon.url)

        // Never leak local/loopback/intranet hostnames to external favicon services.
        if !isPrivateOrLocalHost(host) {
            var googleS2 = URLComponents()
            googleS2.scheme = "https"
            googleS2.host = "www.google.com"
            googleS2.path = "/s2/favicons"
            googleS2.queryItems = [
                URLQueryItem(name: "domain", value: host),
                URLQueryItem(name: "sz", value: "64"),
            ]
            appendIfUnique(googleS2.url)

            var duckDuckGo = URLComponents()
            duckDuckGo.scheme = "https"
            duckDuckGo.host = "icons.duckduckgo.com"
            duckDuckGo.path = "/ip3/\(host).ico"
            appendIfUnique(duckDuckGo.url)
        }

        return candidates
    }

    /// Safely extracts and ranks icon URLs from the first 64 KiB of an HTML document's `<head>`.
    ///
    /// Security & ranking invariants:
    /// - Linear O(n) parser (zero regex backtracking / ReDoS risk).
    /// - Matches `<link>` tags whose `rel` tokens include `apple-touch-icon`, `apple-touch-icon-precomposed`,
    ///   or `icon` (including `shortcut icon`), while ignoring `mask-icon` / `manifest`.
    /// - Resolves relative `href` via `URL(string:relativeTo:)` and enforces `http`/`https` only.
    /// - Blocks public internet pages from referencing private/loopback hosts (SSRF defense).
    /// - Prioritizes raster formats (`.png`, `.ico`, `.webp`, `.jpg`, `.jpeg`) over unknown extensions and `.svg`.
    public nonisolated static func extractFaviconURLsFromHTMLHead(
        _ htmlData: Data,
        baseURL: URL
    ) -> [URL] {
        guard !htmlData.isEmpty else { return [] }
        let bounded = htmlData.prefix(maxHtmlHeadProbeBytes)
        let rawText = String(data: bounded, encoding: .utf8)
            ?? String(data: bounded, encoding: .isoLatin1)
            ?? ""
        guard !rawText.isEmpty else { return [] }

        // Restrict scan to `<head>...</head>` when closing tag is present.
        let lowerForHead = rawText.lowercased()
        let scanText: String
        if let headEndRange = lowerForHead.range(of: "</head>") {
            let offset = lowerForHead.distance(from: lowerForHead.startIndex, to: headEndRange.upperBound)
            if let endIdx = rawText.index(rawText.startIndex, offsetBy: offset, limitedBy: rawText.endIndex) {
                scanText = String(rawText[..<endIdx])
            } else {
                scanText = rawText
            }
        } else {
            scanText = rawText
        }

        let baseIsPublic = baseURL.host.map { !isPrivateOrLocalHost($0) } ?? false
        var scored: [(priority: Int, order: Int, url: URL)] = []
        var seen = Set<String>()
        var orderCounter = 0

        let scalars = Array(scanText.unicodeScalars)
        let count = scalars.count
        var i = 0

        while i < count {
            if scalars[i] == "<" {
                // Skip HTML comments `<!-- ... -->` so commented-out `<link>` tags are never parsed.
                if i + 3 < count,
                   scalars[i + 1] == "!",
                   scalars[i + 2] == "-",
                   scalars[i + 3] == "-"
                {
                    var endComment = i + 4
                    var closed = false
                    while endComment + 2 < count {
                        if scalars[endComment] == "-",
                           scalars[endComment + 1] == "-",
                           scalars[endComment + 2] == ">"
                        {
                            i = endComment + 3
                            closed = true
                            break
                        }
                        endComment += 1
                    }
                    if !closed {
                        break
                    }
                    continue
                }

                // Match `<link` followed by ASCII whitespace (case-insensitive).
                if i + 5 < count,
                   asciiLower(scalars[i + 1]) == "l",
                   asciiLower(scalars[i + 2]) == "i",
                   asciiLower(scalars[i + 3]) == "n",
                   asciiLower(scalars[i + 4]) == "k",
                   isAsciiSpace(scalars[i + 5])
                {
                    let attrStart = i + 6
                    var j = attrStart
                    var activeQuote: UnicodeScalar? = nil
                    while j < count {
                        let sc = scalars[j]
                        if let q = activeQuote {
                            if sc == q { activeQuote = nil }
                        } else if sc == "\"" || sc == "'" {
                            activeQuote = sc
                        } else if sc == ">" {
                            break
                        }
                        j += 1
                    }
                    let attrs = parseHTMLAttributes(scalars[attrStart..<min(j, count)])
                    if let relRaw = attrs["rel"], let hrefRaw = attrs["href"] {
                        let relTokens = Set(
                            relRaw
                                .lowercased()
                                .split(whereSeparator: { $0.isWhitespace })
                                .map(String.init)
                        )
                        let isAppleTouch = relTokens.contains("apple-touch-icon")
                            || relTokens.contains("apple-touch-icon-precomposed")
                        let isStandardIcon = relTokens.contains("icon")
                        if isAppleTouch || isStandardIcon {
                            let cleanedHref = decodeBasicHTMLEntities(hrefRaw)
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            if let resolved = URL(string: cleanedHref, relativeTo: baseURL)?.absoluteURL,
                               let sanitized = sanitizedFaviconURL(from: resolved.absoluteString)
                            {
                                let iconHost = sanitized.host?.lowercased() ?? ""
                                if !(baseIsPublic && isPrivateOrLocalHost(iconHost)) {
                                    if seen.insert(sanitized.absoluteString).inserted {
                                        let priority = iconCandidatePriority(
                                            url: sanitized,
                                            typeAttr: attrs["type"],
                                            isAppleTouch: isAppleTouch
                                        )
                                        scored.append((priority: priority, order: orderCounter, url: sanitized))
                                        orderCounter += 1
                                    }
                                }
                            }
                        }
                    }
                    i = min(j + 1, count)
                    continue
                }
            }
            i += 1
        }

        scored.sort { lhs, rhs in
            if lhs.priority != rhs.priority {
                return lhs.priority < rhs.priority
            }
            return lhs.order < rhs.order
        }
        return Array(scored.prefix(8).map(\.url))
    }

    private let cache = NSCache<NSString, NSImage>()
    private var inFlightCallbacks: [String: [@MainActor (NSImage?) -> Void]] = [:]
    private var failedAtByKey: [String: Date] = [:]
    private let fetcher: DataFetcher
    private let htmlHeadFetcher: DataFetcher
    public let notificationCenter: NotificationCenter

    /// Primary writable disk cache directory (`nil` for pure in-memory instances such as isolated tests).
    public let diskCacheDirectory: URL?
    /// Additional read-only (or store-scoped) disk cache directories searched before network fetches.
    public private(set) var registeredDiskCacheDirectories: [URL] = []

    public init(
        countLimit: Int = 256,
        diskCacheDirectory: URL? = nil,
        notificationCenter: NotificationCenter = .default,
        fetcher: DataFetcher? = nil,
        htmlHeadFetcher: DataFetcher? = nil
    ) {
        self.cache.countLimit = countLimit
        self.diskCacheDirectory = diskCacheDirectory
        self.notificationCenter = notificationCenter
        self.fetcher = fetcher ?? Self.defaultDataFetcher
        if let htmlHeadFetcher {
            self.htmlHeadFetcher = htmlHeadFetcher
        } else if let customFetcher = fetcher {
            self.htmlHeadFetcher = { url in
                let raw = try await customFetcher(url)
                return Data(raw.prefix(FaviconCache.maxHtmlHeadProbeBytes))
            }
        } else {
            self.htmlHeadFetcher = Self.defaultHtmlHeadFetcher
        }
    }

    /// Registers an additional store-scoped disk cache directory (e.g. `<dataDir>/favicons`)
    /// so migrated Brave/Chrome/Arc favicons load instantaneously offline with zero cross-profile leakage.
    public func registerDiskCacheDirectory(_ directory: URL?) {
        guard let directory else { return }
        let standardized = directory.standardizedFileURL
        if let primary = diskCacheDirectory?.standardizedFileURL, primary == standardized {
            return
        }
        if !registeredDiskCacheDirectories.contains(where: { $0.standardizedFileURL == standardized }) {
            registeredDiskCacheDirectories.insert(standardized, at: 0)
        }
        // Clear stale negative cache entries so freshly migrated icons are picked up immediately.
        failedAtByKey.removeAll()
    }

    /// Returns a cached favicon immediately if available in memory (or on disk when configured).
    public func cachedImage(for urlString: String) -> NSImage? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let hit = cache.object(forKey: trimmed as NSString) {
            return hit
        }
        if let diskImage = loadDecodedImageFromDisk(forKey: trimmed) {
            cache.setObject(diskImage, forKey: trimmed as NSString)
            return diskImage
        }
        return nil
    }

    /// Returns a cached favicon immediately for a web page URL by checking memory and disk caches
    /// across `explicitIconURL`, normalized page URL key, and host key.
    public func cachedFavicon(forPageURL pageURLString: String, explicitIconURL: String? = nil) -> NSImage? {
        guard let pageURL = Self.sanitizedFaviconURL(from: pageURLString),
              let host = pageURL.host?.lowercased(), !host.isEmpty
        else {
            return nil
        }

        let keys = lookupKeys(forPageURL: pageURL.absoluteString, host: host, explicitIconURL: explicitIconURL)
        for key in keys {
            if let hit = cache.object(forKey: key as NSString) {
                return hit
            }
        }
        for key in keys {
            if let diskImage = loadDecodedImageFromDisk(forKey: key) {
                storeInMemory(diskImage, keys: keys)
                return diskImage
            }
        }
        return nil
    }

    /// Seeds the memory cache directly (useful for testing or in-memory favicon delivery).
    public func setImage(_ image: NSImage, for urlString: String) {
        cache.setObject(image, forKey: urlString as NSString)
        failedAtByKey.removeValue(forKey: urlString)
    }

    /// Stores validated raw image bytes in both memory and primary disk cache (when configured)
    /// indexed by page URL, host, and optional explicit icon URL.
    @discardableResult
    public func storeRawImageData(
        _ data: Data,
        forPageURL pageURLString: String,
        iconURL: String? = nil
    ) -> NSImage? {
        guard !data.isEmpty,
              data.count <= Self.maxPayloadBytes,
              let pageURL = Self.sanitizedFaviconURL(from: pageURLString),
              let host = pageURL.host?.lowercased(), !host.isEmpty,
              let decoded = Self.makeScaledFavicon(from: data)
        else {
            return nil
        }

        let keys = lookupKeys(forPageURL: pageURL.absoluteString, host: host, explicitIconURL: iconURL)
        storeInMemory(decoded, keys: keys)
        for key in keys {
            failedAtByKey.removeValue(forKey: key)
        }
        if let diskDir = diskCacheDirectory {
            Self.ensureDirectoryExists(diskDir)
            for key in keys {
                Self.writeRawBytes(data, forKey: key, in: diskDir)
            }
        }
        return decoded
    }

    /// Clears all cached favicons from memory and resets negative-cache cooldowns.
    public func removeAll() {
        cache.removeAllObjects()
        failedAtByKey.removeAll()
    }

    /// Loads a direct favicon URL asynchronously, invoking `completion` on `@MainActor`.
    public func loadImage(
        for urlString: String,
        completion: @escaping @MainActor (NSImage?) -> Void
    ) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = Self.sanitizedFaviconURL(from: trimmed) else {
            completion(nil)
            return
        }

        let key = url.absoluteString
        if let existing = cachedImage(for: key) {
            completion(existing)
            return
        }

        if inFlightCallbacks[key] != nil {
            inFlightCallbacks[key]?.append(completion)
            return
        }

        inFlightCallbacks[key] = [completion]
        let fetcher = self.fetcher
        let primaryDiskDir = self.diskCacheDirectory

        Task.detached(priority: .userInitiated) { [weak self] in
            let imageData: Data?
            do {
                let raw = try await fetcher(url)
                if raw.count > 0 && raw.count <= FaviconCache.maxPayloadBytes && FaviconCache.isDecodableImageData(raw) {
                    imageData = raw
                } else {
                    imageData = nil
                }
            } catch {
                imageData = nil
            }

            if let imageData, let primaryDiskDir {
                FaviconCache.ensureDirectoryExists(primaryDiskDir)
                FaviconCache.writeRawBytes(imageData, forKey: key, in: primaryDiskDir)
            }

            await MainActor.run {
                guard let self else { return }
                let decodedImage = imageData.flatMap { Self.makeScaledFavicon(from: $0) }
                if let decodedImage {
                    self.cache.setObject(decodedImage, forKey: key as NSString)
                    self.failedAtByKey.removeValue(forKey: key)
                }
                let callbacks = self.inFlightCallbacks.removeValue(forKey: key) ?? []
                for cb in callbacks {
                    cb(decodedImage)
                }
            }
        }
    }

    /// Resolves and loads a real website favicon for a bookmark or web page URL:
    /// 1. Checks memory cache and all registered disk caches (including migrated Brave/Chrome `Favicons` DB icons).
    /// 2. Tries `explicitIconURL` (when present) and origin `/favicon.ico`.
    /// 3. Probes the page's HTML `<head>` (<= 64 KiB, zero-cookie ephemeral session) for `<link rel="apple-touch-icon">`
    ///    and `<link rel="icon">` URLs (preferring `.png`/`.ico`/`.webp`/`.jpg` over `.svg`).
    /// 4. Falls back to Google S2 (`sz=64`) and DuckDuckGo (`ip3`) for public internet hosts only.
    /// On success, persists `0600` to disk, clears negative cache, and broadcasts `.prismFaviconDidUpdate`.
    public func loadFavicon(
        forPageURL pageURLString: String,
        explicitIconURL: String? = nil,
        completion: @escaping @MainActor (NSImage?) -> Void
    ) {
        guard let pageURL = Self.sanitizedFaviconURL(from: pageURLString),
              let host = pageURL.host?.lowercased(), !host.isEmpty
        else {
            completion(nil)
            return
        }

        if let immediate = cachedFavicon(forPageURL: pageURL.absoluteString, explicitIconURL: explicitIconURL) {
            completion(immediate)
            return
        }

        let baseKeys = lookupKeys(forPageURL: pageURL.absoluteString, host: host, explicitIconURL: explicitIconURL)
        let requestKey = Self.pageCacheKey(for: pageURL.absoluteString)

        if let failedAt = failedAtByKey[requestKey],
           Date().timeIntervalSince(failedAt) < Self.negativeCacheTTLSeconds
        {
            completion(nil)
            return
        }

        if inFlightCallbacks[requestKey] != nil {
            inFlightCallbacks[requestKey]?.append(completion)
            return
        }

        let allStaticCandidates = Self.candidateFaviconURLs(
            forPageURL: pageURL.absoluteString,
            explicitIconURL: explicitIconURL
        )
        guard !allStaticCandidates.isEmpty else {
            completion(nil)
            return
        }

        // Split static candidates into direct site candidates (explicitIconURL + `/favicon.ico`)
        // and third-party fallback services (Google S2 + DuckDuckGo) so HTML `<head>` probing runs
        // before/alongside third-party services for modern sites like Framer / Next.js / Vercel.
        let directCandidates = allStaticCandidates.filter { url in
            let h = url.host?.lowercased() ?? ""
            return h != "www.google.com" && h != "icons.duckduckgo.com"
        }
        let thirdPartyCandidates = allStaticCandidates.filter { url in
            let h = url.host?.lowercased() ?? ""
            return h == "www.google.com" || h == "icons.duckduckgo.com"
        }

        inFlightCallbacks[requestKey] = [completion]
        let fetcher = self.fetcher
        let headFetcher = self.htmlHeadFetcher
        let primaryDiskDir = self.diskCacheDirectory
        let pageURLCanonical = pageURL.absoluteString
        let isPrivateHost = Self.isPrivateOrLocalHost(host)

        Task.detached(priority: .userInitiated) { [weak self] in
            var resolvedData: Data?
            var resolvedIconURL: String?
            var attemptedURLs = Set<String>()

            func tryFetchImage(_ candidate: URL) async -> Data? {
                guard attemptedURLs.insert(candidate.absoluteString).inserted else { return nil }
                do {
                    let raw = try await fetcher(candidate)
                    guard !raw.isEmpty, raw.count <= FaviconCache.maxPayloadBytes else {
                        return nil
                    }
                    if FaviconCache.isDecodableImageData(raw) {
                        return raw
                    }
                } catch {
                    return nil
                }
                return nil
            }

            // Stage 1: explicit icon URL & origin `/favicon.ico`
            for candidate in directCandidates {
                if let imgData = await tryFetchImage(candidate) {
                    resolvedData = imgData
                    resolvedIconURL = candidate.absoluteString
                    break
                }
            }

            // Stage 2: Safe HTML `<head>` probe (<= 64 KiB, no cookies) for modern `<link rel="apple-touch-icon|icon">`
            if resolvedData == nil, !isPrivateHost {
                if let headData = try? await headFetcher(pageURL), !headData.isEmpty {
                    let htmlCandidates = FaviconCache.extractFaviconURLsFromHTMLHead(headData, baseURL: pageURL)
                    for candidate in htmlCandidates {
                        if let imgData = await tryFetchImage(candidate) {
                            resolvedData = imgData
                            resolvedIconURL = candidate.absoluteString
                            break
                        }
                    }
                }
            }

            // Stage 3: Public-host third-party services (Google S2 / DuckDuckGo)
            if resolvedData == nil {
                for candidate in thirdPartyCandidates {
                    if let imgData = await tryFetchImage(candidate) {
                        resolvedData = imgData
                        resolvedIconURL = candidate.absoluteString
                        break
                    }
                }
            }

            var persistKeys = baseKeys
            if let resolvedIconURL, !persistKeys.contains(resolvedIconURL) {
                persistKeys.insert(resolvedIconURL, at: 0)
            }

            if let resolvedData, let primaryDiskDir {
                FaviconCache.ensureDirectoryExists(primaryDiskDir)
                for key in persistKeys {
                    FaviconCache.writeRawBytes(resolvedData, forKey: key, in: primaryDiskDir)
                }
            }

            let finalKeys = persistKeys
            let finalIconURL = resolvedIconURL
            await MainActor.run {
                guard let self else { return }
                let decodedImage = resolvedData.flatMap { Self.makeScaledFavicon(from: $0) }
                if let decodedImage {
                    self.storeInMemory(decodedImage, keys: finalKeys)
                    for key in finalKeys {
                        self.failedAtByKey.removeValue(forKey: key)
                    }
                    self.postFaviconDidUpdate(
                        pageURL: pageURLCanonical,
                        host: host,
                        iconURL: finalIconURL
                    )
                } else {
                    self.failedAtByKey[requestKey] = Date()
                }
                let callbacks = self.inFlightCallbacks.removeValue(forKey: requestKey) ?? []
                for cb in callbacks {
                    cb(decodedImage)
                }
            }
        }
    }

    /// Downloads and caches a resolved favicon URL reported by a live CEF tab (`OnFaviconURLChange`),
    /// writing `0600` disk entries under page, host, and iconURL keys, clearing negative cache,
    /// and broadcasting `.prismFaviconDidUpdate` so Bookmarks Bar buttons refresh immediately.
    public func recordResolvedFavicon(
        forPageURL pageURLString: String,
        iconURL iconURLString: String,
        completion: (@MainActor (NSImage?) -> Void)? = nil
    ) {
        guard let pageURL = Self.sanitizedFaviconURL(from: pageURLString),
              let pageHost = pageURL.host?.lowercased(), !pageHost.isEmpty,
              let iconURL = Self.sanitizedFaviconURL(from: iconURLString),
              let iconHost = iconURL.host?.lowercased(), !iconHost.isEmpty
        else {
            completion?(nil)
            return
        }

        // Prevent a public page from triggering fetches against private/loopback network hosts.
        if !Self.isPrivateOrLocalHost(pageHost) && Self.isPrivateOrLocalHost(iconHost) {
            completion?(nil)
            return
        }

        let keys = lookupKeys(
            forPageURL: pageURL.absoluteString,
            host: pageHost,
            explicitIconURL: iconURL.absoluteString
        )

        if let existing = cachedImage(for: iconURL.absoluteString) {
            storeInMemory(existing, keys: keys)
            for key in keys {
                failedAtByKey.removeValue(forKey: key)
            }
            // Ensure `pageKey` and `hostKey` are also persisted on disk when raw bytes exist in cache.
            if let primaryDiskDir = diskCacheDirectory,
               let rawBytes = loadRawBytesFromDisk(forKey: iconURL.absoluteString)
            {
                Self.ensureDirectoryExists(primaryDiskDir)
                for key in keys {
                    Self.writeRawBytes(rawBytes, forKey: key, in: primaryDiskDir)
                }
            }
            postFaviconDidUpdate(
                pageURL: pageURL.absoluteString,
                host: pageHost,
                iconURL: iconURL.absoluteString
            )
            completion?(existing)
            return
        }

        let fetcher = self.fetcher
        let primaryDiskDir = self.diskCacheDirectory
        let pageURLCanonical = pageURL.absoluteString
        let iconURLCanonical = iconURL.absoluteString

        Task.detached(priority: .userInitiated) { [weak self] in
            var resolvedData: Data?
            if let raw = try? await fetcher(iconURL),
               !raw.isEmpty,
               raw.count <= FaviconCache.maxPayloadBytes,
               FaviconCache.isDecodableImageData(raw)
            {
                resolvedData = raw
            }

            if let resolvedData, let primaryDiskDir {
                FaviconCache.ensureDirectoryExists(primaryDiskDir)
                for key in keys {
                    FaviconCache.writeRawBytes(resolvedData, forKey: key, in: primaryDiskDir)
                }
            }

            await MainActor.run {
                guard let self else { return }
                let decodedImage = resolvedData.flatMap { Self.makeScaledFavicon(from: $0) }
                if let decodedImage {
                    self.storeInMemory(decodedImage, keys: keys)
                    for key in keys {
                        self.failedAtByKey.removeValue(forKey: key)
                    }
                    self.postFaviconDidUpdate(
                        pageURL: pageURLCanonical,
                        host: pageHost,
                        iconURL: iconURLCanonical
                    )
                }
                completion?(decodedImage)
            }
        }
    }

    private func postFaviconDidUpdate(pageURL: String, host: String, iconURL: String?) {
        var userInfo: [AnyHashable: Any] = [
            Self.pageURLUserInfoKey: pageURL,
            Self.hostUserInfoKey: host,
        ]
        if let iconURL, !iconURL.isEmpty {
            userInfo[Self.iconURLUserInfoKey] = iconURL
        }
        notificationCenter.post(
            name: .prismFaviconDidUpdate,
            object: self,
            userInfo: userInfo
        )
    }

    // MARK: - Private Helpers

    private func lookupKeys(
        forPageURL pageURL: String,
        host: String,
        explicitIconURL: String?
    ) -> [String] {
        var keys: [String] = []
        if let explicitIconURL, let validIcon = Self.sanitizedFaviconURL(from: explicitIconURL) {
            keys.append(validIcon.absoluteString)
        }
        keys.append(Self.pageCacheKey(for: pageURL))
        keys.append(Self.hostCacheKey(forHost: host))
        return keys
    }

    private func storeInMemory(_ image: NSImage, keys: [String]) {
        for key in keys {
            cache.setObject(image, forKey: key as NSString)
        }
    }

    private func allDiskSearchDirectories() -> [URL] {
        var dirs = registeredDiskCacheDirectories
        if let primary = diskCacheDirectory {
            dirs.append(primary)
        }
        return dirs
    }

    private func loadRawBytesFromDisk(forKey key: String) -> Data? {
        let directories = allDiskSearchDirectories()
        guard !directories.isEmpty else { return nil }
        let fileName = Self.diskCacheFileName(forKey: key)
        for directory in directories {
            let fileURL = directory.appendingPathComponent(fileName)
            if let data = Self.readRawBytesNoFollow(at: fileURL),
               !data.isEmpty,
               data.count <= Self.maxPayloadBytes
            {
                return data
            }
        }
        return nil
    }

    private func loadDecodedImageFromDisk(forKey key: String) -> NSImage? {
        guard let data = loadRawBytesFromDisk(forKey: key),
              let image = Self.makeScaledFavicon(from: data)
        else {
            return nil
        }
        return image
    }

    private nonisolated static func sanitizedFaviconURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host, !host.isEmpty
        else {
            return nil
        }
        return url
    }

    /// Evaluates whether an HTTP redirect from `originalURL` to `targetURL` is safe:
    /// - Strictly requires `http://` or `https://` target scheme with a non-empty host.
    /// - Blocks public internet requests from redirecting to loopback, link-local metadata,
    ///   `0.0.0.0`, RFC 1918 private IPv4, IPv6 ULA/link-local, or IPv4-mapped private IPv6 hosts.
    public nonisolated static func shouldAllowRedirect(
        from originalURL: URL?,
        to targetURL: URL?
    ) -> Bool {
        guard let targetURL,
              let safeTarget = sanitizedFaviconURL(from: targetURL.absoluteString),
              let targetHost = safeTarget.host, !targetHost.isEmpty
        else {
            return false
        }

        let targetIsPrivate = isPrivateOrLocalHost(targetHost)
        if !targetIsPrivate {
            return true
        }

        // Only allow redirecting to a private host if the original request was already targeting
        // a private/local host (and never allow redirecting to unspecified `0.0.0.0` or cloud metadata `169.254.*`).
        let normalizedTarget = normalizeHostForCheck(targetHost)
        if normalizedTarget == "0.0.0.0"
            || normalizedTarget.hasPrefix("0.")
            || normalizedTarget.hasPrefix("169.254.")
            || normalizedTarget == "::"
            || normalizedTarget.contains("169.254.")
            || normalizedTarget.contains("a9fe:")
        {
            return false
        }
        guard let origHost = originalURL?.host, !origHost.isEmpty else {
            return false
        }
        return isPrivateOrLocalHost(origHost)
    }

    /// Returns `true` for loopback, local/internal hostnames, unspecified `0.0.0.0`, link-local
    /// metadata (`169.254.*`), RFC 1918 private IPv4, CGNAT (`100.64.0.0/10`), IPv6 ULA (`fc00::/7`),
    /// IPv6 link-local (`fe80::/10`), and IPv4-mapped IPv6 private addresses (`::ffff:...`).
    public nonisolated static func isPrivateOrLocalHost(_ host: String) -> Bool {
        let lower = normalizeHostForCheck(host)
        guard !lower.isEmpty else { return true }

        if lower == "localhost"
            || lower.hasSuffix(".localhost")
            || lower.hasSuffix(".local")
            || lower.hasSuffix(".internal")
            || lower == "::"
            || lower == "::1"
            || lower == "0:0:0:0:0:0:0:0"
            || lower == "0:0:0:0:0:0:0:1"
        {
            return true
        }

        // Dotted-quad IPv4 private / loopback / link-local / unspecified / CGNAT checks.
        if isPrivateIPv4Dotted(lower) {
            return true
        }

        // IPv6 checks (strip optional zone identifier `%...`).
        let ipv6 = lower.split(separator: "%", maxSplits: 1).first.map(String.init) ?? lower
        if ipv6.contains(":") {
            // IPv4-mapped IPv6 (`::ffff:127.0.0.1` or normalized hex `::ffff:7f00:1`).
            if let mappedRange = ipv6.range(of: "::ffff:") {
                let tail = String(ipv6[mappedRange.upperBound...])
                if isPrivateIPv4Dotted(tail) {
                    return true
                }
                if let dottedFromHex = ipv4DottedFromMappedIPv6Hex(tail),
                   isPrivateIPv4Dotted(dottedFromHex)
                {
                    return true
                }
            }
            if let firstGroup = ipv6.split(separator: ":", omittingEmptySubsequences: false).first,
               !firstGroup.isEmpty,
               let firstWord = UInt16(firstGroup, radix: 16)
            {
                // IPv6 ULA: fc00::/7 (`0xfc00...0xfdff`)
                if (firstWord & 0xFE00) == 0xFC00 {
                    return true
                }
                // IPv6 Link-Local: fe80::/10 (`0xfe80...0xfebf`)
                if (firstWord & 0xFFC0) == 0xFE80 {
                    return true
                }
            }
            // Expanded loopback/unspecified forms such as `0000:0000:...:0001` or `0:0:...:ffff:7f00:1`
            let groups = ipv6.split(separator: ":")
            if groups.count == 8, groups.allSatisfy({ UInt16($0, radix: 16) != nil }) {
                let words = groups.compactMap { UInt16($0, radix: 16) }
                if words.count == 8 {
                    let prefixZeros = words[0...5].allSatisfy { $0 == 0 }
                    if prefixZeros && words[6] == 0 && (words[7] == 0 || words[7] == 1) {
                        return true
                    }
                    if words[0...4].allSatisfy({ $0 == 0 }) && words[5] == 0xFFFF {
                        let a = (words[6] >> 8) & 0xFF
                        let b = words[6] & 0xFF
                        let c = (words[7] >> 8) & 0xFF
                        let d = words[7] & 0xFF
                        if isPrivateIPv4Octets(Int(a), Int(b), Int(c), Int(d)) {
                            return true
                        }
                    }
                }
            }
        }

        return false
    }

    private nonisolated static func normalizeHostForCheck(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("[") && s.hasSuffix("]") && s.count >= 2 {
            s = String(s.dropFirst().dropLast())
        }
        while s.hasSuffix(".") {
            s.removeLast()
        }
        return s
    }

    private nonisolated static func isPrivateIPv4Dotted(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4,
              let a = Int(parts[0]), let b = Int(parts[1]),
              let c = Int(parts[2]), let d = Int(parts[3]),
              (0...255).contains(a), (0...255).contains(b),
              (0...255).contains(c), (0...255).contains(d)
        else {
            return false
        }
        return isPrivateIPv4Octets(a, b, c, d)
    }

    private nonisolated static func isPrivateIPv4Octets(_ a: Int, _ b: Int, _ c: Int, _ d: Int) -> Bool {
        if a == 0 || a == 10 || a == 127 { return true }
        if a == 169 && b == 254 { return true }
        if a == 172 && (16...31).contains(b) { return true }
        if a == 192 && b == 168 { return true }
        if a == 100 && (64...127).contains(b) { return true }
        _ = (c, d)
        return false
    }

    private nonisolated static func ipv4DottedFromMappedIPv6Hex(_ tail: String) -> String? {
        let parts = tail.split(separator: ":")
        guard parts.count == 2,
              let hi = UInt16(parts[0], radix: 16),
              let lo = UInt16(parts[1], radix: 16)
        else {
            return nil
        }
        return "\((hi >> 8) & 0xFF).\(hi & 0xFF).\((lo >> 8) & 0xFF).\(lo & 0xFF)"
    }

    private nonisolated static func isDecodableImageData(_ data: Data) -> Bool {
        guard let image = NSImage(data: data),
              image.isValid,
              !image.representations.isEmpty,
              image.size.width > 0,
              image.size.height > 0
        else {
            return false
        }
        return true
    }

    private nonisolated static func makeScaledFavicon(from data: Data) -> NSImage? {
        guard let rawImage = NSImage(data: data),
              rawImage.isValid,
              !rawImage.representations.isEmpty,
              rawImage.size.width > 0,
              rawImage.size.height > 0
        else {
            return nil
        }
        rawImage.size = NSSize(width: 16, height: 16)
        rawImage.isTemplate = false
        return rawImage
    }

    private nonisolated static func ensureDirectoryExists(_ directory: URL) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try? fm.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        }
    }

    private nonisolated static func writeRawBytes(_ data: Data, forKey key: String, in directory: URL) {
        let destURL = directory.appendingPathComponent(diskCacheFileName(forKey: key))
        let tempURL = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
        let tempPath = tempURL.path
        let destPath = destURL.path

        let fd = tempPath.withCString { cPath in
            Darwin.open(cPath, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, mode_t(0o600))
        }
        guard fd >= 0 else { return }

        var shouldUnlink = true
        defer {
            Darwin.close(fd)
            if shouldUnlink {
                tempPath.withCString { _ = Darwin.unlink($0) }
            }
        }

        _ = Darwin.fchmod(fd, mode_t(0o600))
        let writeSucceeded: Bool = data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return false }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += written
            }
            return true
        }
        guard writeSucceeded else { return }

        let renamed = tempPath.withCString { src in
            destPath.withCString { dst in
                Darwin.rename(src, dst)
            }
        }
        if renamed == 0 {
            shouldUnlink = false
            _ = destPath.withCString { Darwin.chmod($0, mode_t(0o600)) }
        }
    }

    private nonisolated static func readRawBytesNoFollow(at url: URL) -> Data? {
        let fd = url.path.withCString { cPath in
            Darwin.open(cPath, O_RDONLY | O_NOFOLLOW)
        }
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = buffer.withUnsafeMutableBytes { ptr in
                Darwin.read(fd, ptr.baseAddress, ptr.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            data.append(buffer, count: n)
            if data.count > maxPayloadBytes {
                return nil
            }
        }
        return data
    }

    private nonisolated static let redirectGuardDelegate = FaviconSafeRedirectDelegate()

    private nonisolated static let ephemeralNoCookieSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 4.0
        config.timeoutIntervalForResource = 6.0
        return URLSession(
            configuration: config,
            delegate: redirectGuardDelegate,
            delegateQueue: nil
        )
    }()

    private nonisolated static let defaultDataFetcher: DataFetcher = { url in
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4.0)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        let (asyncBytes, response) = try await ephemeralNoCookieSession.bytes(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            return Data()
        }
        if response.expectedContentLength > Int64(maxPayloadBytes) {
            return Data()
        }
        var collected = Data()
        collected.reserveCapacity(min(16 * 1024, maxPayloadBytes))
        for try await byte in asyncBytes {
            if collected.count >= maxPayloadBytes {
                // Exceeded hard payload limit: abort streaming early to prevent memory spikes/OOM.
                return Data()
            }
            collected.append(byte)
        }
        return collected
    }

    private nonisolated static let defaultHtmlHeadFetcher: DataFetcher = { url in
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4.0)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("text/html,application/xhtml+xml;q=0.9,*/*;q=0.1", forHTTPHeaderField: "Accept")

        let (asyncBytes, response) = try await ephemeralNoCookieSession.bytes(for: request)
        if let http = response as? HTTPURLResponse {
            guard (200...299).contains(http.statusCode) else { return Data() }
            if let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
               !contentType.contains("html") && !contentType.contains("xml")
            {
                return Data()
            }
        }

        var collected = Data()
        collected.reserveCapacity(min(16 * 1024, maxHtmlHeadProbeBytes))
        let closingHead = Array("</head>".utf8)
        var tailWindow: [UInt8] = []
        tailWindow.reserveCapacity(closingHead.count)

        for try await byte in asyncBytes {
            collected.append(byte)
            let lowered = (byte >= 65 && byte <= 90) ? (byte + 32) : byte
            tailWindow.append(lowered)
            if tailWindow.count > closingHead.count {
                tailWindow.removeFirst()
            }
            if tailWindow == closingHead || collected.count >= maxHtmlHeadProbeBytes {
                break
            }
        }
        return collected
    }

    private nonisolated static func asciiLower(_ scalar: UnicodeScalar) -> UnicodeScalar {
        if scalar.value >= 65 && scalar.value <= 90,
           let lowered = UnicodeScalar(scalar.value + 32)
        {
            return lowered
        }
        return scalar
    }

    private nonisolated static func isAsciiSpace(_ scalar: UnicodeScalar) -> Bool {
        scalar.value == 0x20 || scalar.value == 0x09 || scalar.value == 0x0A || scalar.value == 0x0D || scalar.value == 0x0C
    }

    private nonisolated static func parseHTMLAttributes(_ slice: ArraySlice<UnicodeScalar>) -> [String: String] {
        var result: [String: String] = [:]
        var idx = slice.startIndex
        let end = slice.endIndex

        while idx < end {
            while idx < end && (isAsciiSpace(slice[idx]) || slice[idx] == "/") {
                idx += 1
            }
            guard idx < end else { break }

            let nameStart = idx
            while idx < end && !isAsciiSpace(slice[idx]) && slice[idx] != "=" && slice[idx] != "/" {
                idx += 1
            }
            let attrName = String(String.UnicodeScalarView(slice[nameStart..<idx])).lowercased()
            guard !attrName.isEmpty else {
                idx += 1
                continue
            }

            while idx < end && isAsciiSpace(slice[idx]) {
                idx += 1
            }
            guard idx < end, slice[idx] == "=" else {
                result[attrName] = ""
                continue
            }
            idx += 1 // skip '='
            while idx < end && isAsciiSpace(slice[idx]) {
                idx += 1
            }
            guard idx < end else { break }

            let value: String
            if slice[idx] == "\"" || slice[idx] == "'" {
                let quote = slice[idx]
                idx += 1
                let valStart = idx
                while idx < end && slice[idx] != quote {
                    idx += 1
                }
                value = String(String.UnicodeScalarView(slice[valStart..<idx]))
                if idx < end && slice[idx] == quote {
                    idx += 1
                }
            } else {
                let valStart = idx
                while idx < end && !isAsciiSpace(slice[idx]) {
                    idx += 1
                }
                value = String(String.UnicodeScalarView(slice[valStart..<idx]))
            }
            result[attrName] = value
        }
        return result
    }

    private nonisolated static func decodeBasicHTMLEntities(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#38;", with: "&")
            .replacingOccurrences(of: "&#x26;", with: "&")
    }

    private nonisolated static func iconCandidatePriority(
        url: URL,
        typeAttr: String?,
        isAppleTouch: Bool
    ) -> Int {
        let ext = url.pathExtension.lowercased()
        let mime = typeAttr?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

        let isSVG = (ext == "svg" || ext == "svgz" || mime.contains("svg"))
        if isSVG {
            return 90
        }
        let isRaster = (ext == "png" || ext == "ico" || ext == "webp" || ext == "jpg" || ext == "jpeg" || ext == "gif")
            || mime.contains("png")
            || mime.contains("icon")
            || mime.contains("webp")
            || mime.contains("jpeg")
            || mime.contains("jpg")

        if isRaster {
            if ext == "png" || mime.contains("png") {
                return isAppleTouch ? 0 : 1
            }
            return isAppleTouch ? 2 : 3
        }
        return isAppleTouch ? 10 : 20
    }
}

/// Lightweight `URLSessionTaskDelegate` enforcing zero-cookie SSRF redirect protection on
/// `FaviconCache.ephemeralNoCookieSession`.
private final class FaviconSafeRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let originURL = task.originalRequest?.url ?? task.currentRequest?.url
        guard FaviconCache.shouldAllowRedirect(from: originURL, to: request.url) else {
            completionHandler(nil)
            return
        }
        var sanitizedRequest = request
        sanitizedRequest.httpShouldHandleCookies = false
        completionHandler(sanitizedRequest)
    }
}
