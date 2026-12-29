import AppKit
import Darwin
import Foundation
import SwiftUI

// MARK: - View-Source URL Helper

/// Strict validator and converter for `view-source:` browser URLs.
///
/// Security invariants:
/// - Only `http://` and `https://` target URLs are accepted.
/// - Strictly rejects `file:`, `javascript:`, `data:`, `prism:`, `about:`, `blob:`,
///   `vbscript:`, `chrome:`, `chrome-extension:`, `devtools:`, `ftp:`, empty strings,
///   control characters, whitespace, backslashes, and nested `view-source:view-source:` URLs.
public enum ViewSourceURLHelper: Sendable {
    /// Canonical lowercase scheme prefix used by Chromium/Brave/Prism.
    public static let schemePrefix = "view-source:"

    /// Constructs a canonical `view-source:http(s)://...` URL from a webpage URL.
    ///
    /// Returns `nil` for empty strings, non-`http(s)` schemes, missing hosts,
    /// control/whitespace characters, or already-prefixed `view-source:` URLs.
    public static func makeViewSourceURL(for pageURL: String) -> String? {
        guard let normalizedTarget = normalizedHTTPTargetURL(pageURL) else {
            return nil
        }
        return "\(schemePrefix)\(normalizedTarget)"
    }

    /// Extracts and validates the underlying `http://` or `https://` URL from a `view-source:` URL.
    ///
    /// Strictly prevents double-nested `view-source:view-source:` URLs and any non-`http(s)` scheme.
    public static func extractTargetURL(from viewSourceURL: String) -> String? {
        let trimmed = viewSourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > schemePrefix.count else {
            return nil
        }
        guard !containsDisallowedControlOrSlashCharacters(trimmed) else {
            return nil
        }
        guard trimmed.prefix(schemePrefix.count).lowercased() == schemePrefix else {
            return nil
        }

        let rawTarget = String(trimmed.dropFirst(schemePrefix.count))
        guard !rawTarget.isEmpty else {
            return nil
        }
        // Reject leading whitespace right after `view-source:` (e.g. `view-source: https://...`
        // or `view-source: view-source:https://...`).
        if let firstScalar = rawTarget.unicodeScalars.first,
           CharacterSet.whitespacesAndNewlines.contains(firstScalar)
        {
            return nil
        }
        // Explicitly prevent nested `view-source:view-source:` chains.
        if rawTarget.lowercased().hasPrefix(schemePrefix) {
            return nil
        }

        return normalizedHTTPTargetURL(rawTarget)
    }

    /// Returns `true` if and only if `urlString` is a strictly valid `view-source:http(s)://...` URL.
    public static func isViewSourceURL(_ urlString: String) -> Bool {
        extractTargetURL(from: urlString) != nil
    }

    /// Returns a concise human-readable tab title for a `view-source:` URL.
    public static func displayTitle(for viewSourceURL: String) -> String {
        guard let target = extractTargetURL(from: viewSourceURL) else {
            return ViewSourceL10n.t("view_source.title")
        }
        if let parsed = URL(string: target), let host = parsed.host, !host.isEmpty {
            let path = parsed.path
            if !path.isEmpty && path != "/" {
                return "\(schemePrefix)\(host)\(path)"
            }
            return "\(schemePrefix)\(host)"
        }
        return "\(schemePrefix)\(target)"
    }

    // MARK: - Internal Validation

    private static func normalizedHTTPTargetURL(_ rawInput: String) -> String? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        guard !containsDisallowedControlOrSlashCharacters(trimmed) else {
            return nil
        }

        // Reject any embedded whitespace inside URLs.
        if trimmed.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }) {
            return nil
        }

        // Reject nested `view-source:` prefix up front.
        let lower = trimmed.lowercased()
        if lower.hasPrefix(schemePrefix) {
            return nil
        }

        // Require explicit `http://` or `https://` authority syntax.
        let normalizedScheme: String
        let remainderAfterScheme: Substring
        if lower.hasPrefix("https://") {
            normalizedScheme = "https"
            remainderAfterScheme = trimmed.dropFirst("https://".count)
        } else if lower.hasPrefix("http://") {
            normalizedScheme = "http"
            remainderAfterScheme = trimmed.dropFirst("http://".count)
        } else {
            return nil
        }

        guard !remainderAfterScheme.isEmpty else {
            return nil
        }

        let canonicalCandidate = "\(normalizedScheme)://\(remainderAfterScheme)"
        guard let components = URLComponents(string: canonicalCandidate),
              let scheme = components.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = components.host,
              !host.isEmpty,
              let resolvedURL = components.url,
              resolvedURL.host?.isEmpty == false
        else {
            return nil
        }

        return resolvedURL.absoluteString
    }

    private static func containsDisallowedControlOrSlashCharacters(_ value: String) -> Bool {
        for scalar in value.unicodeScalars {
            if scalar.value == 0 || scalar.value < 0x20 || scalar.value == 0x7F || scalar == "\\" {
                return true
            }
        }
        return false
    }
}

// MARK: - SSRF-Hardened Cookie-Free Page Source Fetcher

/// Typed errors emitted when validating or fetching page source asynchronously.
public enum ViewSourceFetchError: Error, Sendable, Equatable, LocalizedError {
    case invalidURL
    case unsupportedScheme(String)
    case blockedBySSRFGuard(host: String)
    case redirectBlocked(host: String)
    case httpError(statusCode: Int)
    case responseTooLarge(maxBytes: Int)
    case networkError(String)
    case decodingFailed

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return ViewSourceL10n.t("view_source.error.invalid_url")
        case .unsupportedScheme(let scheme):
            return ViewSourceL10n.t("view_source.error.unsupported_scheme", replacing: ["scheme": scheme])
        case .blockedBySSRFGuard(let host):
            return ViewSourceL10n.t("view_source.error.ssrf_blocked", replacing: ["host": host])
        case .redirectBlocked(let host):
            return ViewSourceL10n.t("view_source.error.redirect_blocked", replacing: ["host": host])
        case .httpError(let statusCode):
            return ViewSourceL10n.t("view_source.error.http_status", replacing: ["code": "\(statusCode)"])
        case .responseTooLarge(let maxBytes):
            let mb = max(1, maxBytes / (1024 * 1024))
            return ViewSourceL10n.t("view_source.error.too_large", replacing: ["mb": "\(mb)"])
        case .networkError(let detail):
            return ViewSourceL10n.t("view_source.error.network", replacing: ["detail": detail])
        case .decodingFailed:
            return ViewSourceL10n.t("view_source.error.decoding")
        }
    }
}

/// Immutable result returned by `ViewSourceFetcher`.
public struct ViewSourceFetchResult: Sendable, Equatable {
    public let targetURL: String
    public let sourceText: String
    public let byteCount: Int
    public let statusCode: Int?
    public let contentType: String?
    public let fromActiveTab: Bool

    public init(
        targetURL: String,
        sourceText: String,
        byteCount: Int,
        statusCode: Int? = nil,
        contentType: String? = nil,
        fromActiveTab: Bool = false
    ) {
        self.targetURL = targetURL
        self.sourceText = sourceText
        self.byteCount = max(0, byteCount)
        self.statusCode = statusCode
        self.contentType = contentType
        self.fromActiveTab = fromActiveTab
    }
}

/// Fetches real webpage HTML source either from a live `TabItem.fetchPageSource`
/// or via an ephemeral, zero-cookie, SSRF-guarded `URLSession`.
public enum ViewSourceFetcher: Sendable {
    /// Maximum response size accepted by the fallback HTTP fetcher (4 MiB).
    public static let maxResponseBytes: Int = 4 * 1024 * 1024

    /// Maximum HTTP redirect hops permitted during cookie-free source fetches.
    public static let maxRedirectCount: Int = 5

    /// Dedicated ephemeral, cookie-free, credential-free `URLSession` with redirect SSRF enforcement.
    private static let cookieFreeSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        config.httpMaximumConnectionsPerHost = 2
        return URLSession(
            configuration: config,
            delegate: ViewSourceSafeRedirectDelegate(),
            delegateQueue: nil
        )
    }()

    /// Returns `true` if `host` resolves syntactically to a loopback, RFC 1918 private,
    /// CGNAT, link-local / cloud metadata, multicast, reserved, or non-standard numeric IPv4 address.
    public static func isSSRFBlockedHost(_ host: String) -> Bool {
        let normalized = normalizeHost(host)
        guard !normalized.isEmpty else {
            return true
        }

        // Reuse FaviconCache's comprehensive private/loopback/IPv6 ULA/link-local checker.
        if FaviconCache.isPrivateOrLocalHost(normalized) {
            return true
        }

        // Cloud metadata and internal service hostnames.
        if normalized == "metadata.google.internal"
            || normalized == "metadata.goog"
            || normalized == "metadata"
            || normalized == "instance-data"
            || normalized.hasSuffix(".home.arpa")
            || normalized.hasSuffix(".lan")
        {
            return true
        }

        // Defend against alternative IPv4 encodings (decimal integer e.g. `2130706433`,
        // hex `0x7f000001`, octal `0177.0.0.1`, shorthand `127.1`) using POSIX `inet_aton`.
        if let ipv4HostOrder = parseNumericIPv4HostOrder(normalized) {
            let a = Int((ipv4HostOrder >> 24) & 0xFF)
            let b = Int((ipv4HostOrder >> 16) & 0xFF)
            let c = Int((ipv4HostOrder >> 8) & 0xFF)
            let d = Int(ipv4HostOrder & 0xFF)
            return isNonPublicIPv4Octets(a, b, c, d)
        }

        return false
    }

    /// Validates that `urlString` (either raw `http(s)://...` or `view-source:http(s)://...`)
    /// is safe for an outbound cookie-free network request with strict SSRF protection.
    public static func validatePublicFetchURL(_ urlString: String) -> Result<URL, ViewSourceFetchError> {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.invalidURL)
        }

        let targetString: String
        if trimmed.lowercased().hasPrefix(ViewSourceURLHelper.schemePrefix) {
            guard let extracted = ViewSourceURLHelper.extractTargetURL(from: trimmed) else {
                return .failure(.invalidURL)
            }
            targetString = extracted
        } else {
            if let schemeEnd = trimmed.firstIndex(of: ":") {
                let rawScheme = String(trimmed[..<schemeEnd]).lowercased()
                if rawScheme != "http" && rawScheme != "https" {
                    return .failure(.unsupportedScheme(rawScheme))
                }
            }
            guard let normalized = ViewSourceURLHelper.makeViewSourceURL(for: trimmed),
                  let extracted = ViewSourceURLHelper.extractTargetURL(from: normalized)
            else {
                return .failure(.invalidURL)
            }
            targetString = extracted
        }

        guard let components = URLComponents(string: targetString),
              let scheme = components.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = components.host,
              !host.isEmpty,
              let url = components.url
        else {
            return .failure(.invalidURL)
        }

        // Block embedded URL credentials (`https://user:pass@host`) to prevent authority-confusion SSRF.
        if components.user != nil || components.password != nil {
            return .failure(.invalidURL)
        }

        if isSSRFBlockedHost(host) {
            return .failure(.blockedBySSRFGuard(host: host))
        }

        return .success(url)
    }

    /// Fetches HTML source asynchronously without cookies, credentials, or cache,
    /// enforcing strict SSRF protection on both the initial target and every redirect hop.
    public static func fetchCookieFreeSource(
        for urlString: String,
        session: URLSession? = nil,
        maxBytes: Int = maxResponseBytes
    ) async -> Result<ViewSourceFetchResult, ViewSourceFetchError> {
        let validatedURL: URL
        switch validatePublicFetchURL(urlString) {
        case .success(let url):
            validatedURL = url
        case .failure(let error):
            return .failure(error)
        }

        var request = URLRequest(url: validatedURL)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(
            "text/html,application/xhtml+xml,application/xml;q=0.9,text/plain;q=0.8,*/*;q=0.5",
            forHTTPHeaderField: "Accept"
        )

        let effectiveMaxBytes = max(1, maxBytes)
        let activeSession = session ?? cookieFreeSession

        do {
            let (asyncBytes, response) = try await activeSession.bytes(for: request)

            if let httpResponse = response as? HTTPURLResponse {
                // Re-validate final response URL in case a custom injected session followed a redirect.
                if let finalURL = httpResponse.url {
                    switch validatePublicFetchURL(finalURL.absoluteString) {
                    case .success:
                        break
                    case .failure:
                        asyncBytes.task.cancel()
                        return .failure(.redirectBlocked(host: finalURL.host ?? finalURL.absoluteString))
                    }
                }

                // When `ViewSourceSafeRedirectDelegate` refuses an unsafe redirect with `completionHandler(nil)`,
                // `URLSession` finishes with the 3xx response; surface `.redirectBlocked` explicitly.
                if (300...399).contains(httpResponse.statusCode),
                   let location = httpResponse.value(forHTTPHeaderField: "Location")
                {
                    let resolvedRedirect = URL(string: location, relativeTo: httpResponse.url ?? validatedURL)?.absoluteURL
                    let candidate = resolvedRedirect?.absoluteString ?? location
                    if case .failure = validatePublicFetchURL(candidate) {
                        asyncBytes.task.cancel()
                        return .failure(.redirectBlocked(host: resolvedRedirect?.host ?? location))
                    }
                }

                guard (200...299).contains(httpResponse.statusCode) else {
                    asyncBytes.task.cancel()
                    return .failure(.httpError(statusCode: httpResponse.statusCode))
                }

                if let rawContentLength = httpResponse.value(forHTTPHeaderField: "Content-Length"),
                   let declaredLength = Int64(rawContentLength.trimmingCharacters(in: .whitespacesAndNewlines)),
                   declaredLength > Int64(effectiveMaxBytes)
                {
                    asyncBytes.task.cancel()
                    return .failure(.responseTooLarge(maxBytes: effectiveMaxBytes))
                }
            }

            // Abort immediately before buffering body bytes when `expectedContentLength` already exceeds `effectiveMaxBytes`.
            if response.expectedContentLength > Int64(effectiveMaxBytes) {
                asyncBytes.task.cancel()
                return .failure(.responseTooLarge(maxBytes: effectiveMaxBytes))
            }

            var data = Data()
            if response.expectedContentLength > 0 {
                let initialCap = min(Int(response.expectedContentLength), min(effectiveMaxBytes, 262_144))
                data.reserveCapacity(initialCap)
            }

            // Stream bytes with a hard ceiling so oversized/chunked responses cannot cause OOM.
            for try await byte in asyncBytes {
                if data.count >= effectiveMaxBytes {
                    asyncBytes.task.cancel()
                    return .failure(.responseTooLarge(maxBytes: effectiveMaxBytes))
                }
                data.append(byte)
            }

            let decodedText: String
            if let utf8 = String(data: data, encoding: .utf8) {
                decodedText = utf8
            } else if let latin1 = String(data: data, encoding: .isoLatin1) {
                decodedText = latin1
            } else {
                return .failure(.decodingFailed)
            }

            let httpResponse = response as? HTTPURLResponse
            let finalURLString = httpResponse?.url?.absoluteString ?? validatedURL.absoluteString
            let contentType = httpResponse?.value(forHTTPHeaderField: "Content-Type")

            return .success(
                ViewSourceFetchResult(
                    targetURL: finalURLString,
                    sourceText: decodedText,
                    byteCount: data.count,
                    statusCode: httpResponse?.statusCode,
                    contentType: contentType,
                    fromActiveTab: false
                )
            )
        } catch let error as URLError {
            if error.code == .cancelled, let blockedHost = error.userInfo["prismBlockedRedirectHost"] as? String {
                return .failure(.redirectBlocked(host: blockedHost))
            }
            return .failure(.networkError(error.localizedDescription))
        } catch {
            return .failure(.networkError(error.localizedDescription))
        }
    }

    /// Prefers fetching live HTML source directly from `preferredTab.fetchPageSource` when available
    /// and matching, falling back to `fetchCookieFreeSource` (with strict SSRF protection) when needed.
    @MainActor
    public static func fetchSource(
        for rawURL: String,
        preferredTab: TabItem?,
        fallbackToNetwork: Bool = true
    ) async -> Result<ViewSourceFetchResult, ViewSourceFetchError> {
        let normalizedTarget: String
        if let extracted = ViewSourceURLHelper.extractTargetURL(from: rawURL) {
            normalizedTarget = extracted
        } else if let wrapped = ViewSourceURLHelper.makeViewSourceURL(for: rawURL),
                  let extracted = ViewSourceURLHelper.extractTargetURL(from: wrapped)
        {
            normalizedTarget = extracted
        } else {
            return .failure(.invalidURL)
        }

        if let tab = preferredTab,
           !tab.isTornDown,
           !tab.isInternalPage,
           let tabCanonical = ViewSourceURLHelper.makeViewSourceURL(for: tab.url),
           let targetCanonical = ViewSourceURLHelper.makeViewSourceURL(for: normalizedTarget),
           tabCanonical == targetCanonical
        {
            let liveSource: String? = await withCheckedContinuation { continuation in
                tab.fetchPageSource { html in
                    continuation.resume(returning: html)
                }
            }
            if let liveSource, !liveSource.isEmpty {
                return .success(
                    ViewSourceFetchResult(
                        targetURL: normalizedTarget,
                        sourceText: liveSource,
                        byteCount: liveSource.utf8.count,
                        statusCode: 200,
                        contentType: "text/html; charset=utf-8",
                        fromActiveTab: true
                    )
                )
            }
        }

        guard fallbackToNetwork else {
            return .failure(.networkError(ViewSourceL10n.t("view_source.error.tab_unavailable")))
        }

        return await fetchCookieFreeSource(for: normalizedTarget)
    }

    // MARK: - Private SSRF Helpers

    private static func normalizeHost(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("[") && s.hasSuffix("]") && s.count >= 2 {
            s = String(s.dropFirst().dropLast())
        }
        while s.hasSuffix(".") {
            s.removeLast()
        }
        return s
    }

    private static func parseNumericIPv4HostOrder(_ host: String) -> UInt32? {
        guard !host.isEmpty else { return nil }
        // Only invoke `inet_aton` when the host consists strictly of IPv4 numeric syntax characters
        // (digits, hex `0x`, dots) so normal DNS hostnames are never treated as IP literals.
        let allowedChars = CharacterSet(charactersIn: "0123456789abcdefABCDEFxX.")
        guard host.unicodeScalars.allSatisfy({ allowedChars.contains($0) }) else {
            return nil
        }

        var addr = in_addr()
        let result = host.withCString { cStr in
            inet_aton(cStr, &addr)
        }
        guard result != 0 else {
            return nil
        }
        return UInt32(bigEndian: addr.s_addr)
    }

    private static func isNonPublicIPv4Octets(_ a: Int, _ b: Int, _ c: Int, _ d: Int) -> Bool {
        if a == 0 || a == 10 || a == 127 { return true }
        if a == 169 && b == 254 { return true }
        if a == 172 && (16...31).contains(b) { return true }
        if a == 192 && b == 168 { return true }
        if a == 100 && (64...127).contains(b) { return true }
        if a == 192 && b == 0 && (c == 0 || c == 2) { return true }
        if a == 198 && (b == 18 || b == 19) { return true }
        if a == 198 && b == 51 && c == 100 { return true }
        if a == 203 && b == 0 && c == 113 { return true }
        if a >= 224 { return true } // Multicast (224.0.0.0/4) & Reserved (240.0.0.0/4)
        _ = d
        return false
    }
}

/// Redirect guard enforcing zero-cookie SSRF protection on every redirect hop.
private final class ViewSourceSafeRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var redirectCounts: [Int: Int] = [:]

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let taskID = task.taskIdentifier
        let hopCount: Int = {
            lock.lock()
            defer { lock.unlock() }
            let next = (redirectCounts[taskID] ?? 0) + 1
            redirectCounts[taskID] = next
            return next
        }()

        guard hopCount <= ViewSourceFetcher.maxRedirectCount,
              let targetURL = request.url,
              case .success = ViewSourceFetcher.validatePublicFetchURL(targetURL.absoluteString)
        else {
            completionHandler(nil)
            return
        }

        var sanitized = request
        sanitized.httpShouldHandleCookies = false
        sanitized.cachePolicy = .reloadIgnoringLocalCacheData
        completionHandler(sanitized)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        redirectCounts.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
    }
}

// MARK: - Line Splitting, Search & Lightweight HTML Syntax Tokenizer

/// Represents a single 1-indexed line of webpage source code.
public struct ViewSourceLine: Identifiable, Sendable, Equatable {
    public let lineNumber: Int
    public let text: String

    public var id: Int { lineNumber }

    public init(lineNumber: Int, text: String) {
        self.lineNumber = lineNumber
        self.text = text
    }
}

/// A syntax-highlighted token produced by `ViewSourceDocumentProcessor.tokenizeHTMLLine(_:)`.
public struct ViewSourceToken: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case plain
        case tagBracket
        case tagName
        case attributeName
        case attributeValue
        case comment
        case doctype
        case entity
    }

    public let kind: Kind
    public let text: String

    public init(kind: Kind, text: String) {
        self.kind = kind
        self.text = text
    }
}

/// Aggregated search hit metrics across a split source document.
public struct ViewSourceSearchResult: Sendable, Equatable {
    public let query: String
    public let totalMatches: Int
    public let matchingLineNumbers: [Int]
    public let matchCountByLine: [Int: Int]

    public var matchingLineCount: Int { matchingLineNumbers.count }
    public var hasMatches: Bool { totalMatches > 0 }

    public init(
        query: String,
        totalMatches: Int,
        matchingLineNumbers: [Int],
        matchCountByLine: [Int: Int]
    ) {
        self.query = query
        self.totalMatches = max(0, totalMatches)
        self.matchingLineNumbers = matchingLineNumbers
        self.matchCountByLine = matchCountByLine
    }

    public static let empty = ViewSourceSearchResult(
        query: "",
        totalMatches: 0,
        matchingLineNumbers: [],
        matchCountByLine: [:]
    )
}

/// Pure-Swift, O(n) source line splitter, search matcher, and HTML syntax highlighter
/// designed to keep UI rendering smooth even on large HTML documents.
public enum ViewSourceDocumentProcessor: Sendable {
    /// Default number of lines rendered per progressive chunk to prevent UI jank on huge pages.
    public static let defaultChunkLineLimit: Int = 500

    /// Maximum character count displayed inline before applying a safety cap (copy still uses full text).
    public static let maxDisplayCharacters: Int = 2_000_000

    /// Maximum per-line character length tokenized for syntax colors; longer minified lines
    /// render their remainder as `.plain` to avoid `AttributedString` layout stalls.
    public static let maxTokenizedLineLength: Int = 4_096

    /// Splits raw source text into 1-based `ViewSourceLine` items, normalizing `\r\n` and `\r`
    /// line endings. Empty input returns `[]`; a single trailing POSIX newline does not produce
    /// a phantom extra blank line.
    public static func splitLines(_ source: String) -> [ViewSourceLine] {
        guard !source.isEmpty else {
            return []
        }

        let normalized = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var rawLines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        if rawLines.count > 1, rawLines.last?.isEmpty == true {
            rawLines.removeLast()
        }

        var result: [ViewSourceLine] = []
        result.reserveCapacity(rawLines.count)
        for (index, slice) in rawLines.enumerated() {
            result.append(ViewSourceLine(lineNumber: index + 1, text: String(slice)))
        }
        return result
    }

    /// Computes non-overlapping match counts across all lines for `query`.
    public static func search(
        _ query: String,
        in lines: [ViewSourceLine],
        caseSensitive: Bool = false
    ) -> ViewSourceSearchResult {
        guard !query.isEmpty, !lines.isEmpty else {
            return ViewSourceSearchResult(
                query: query,
                totalMatches: 0,
                matchingLineNumbers: [],
                matchCountByLine: [:]
            )
        }

        var totalMatches = 0
        var matchingLines: [Int] = []
        var countsByLine: [Int: Int] = [:]

        for line in lines {
            let ranges = matchRanges(of: query, in: line.text, caseSensitive: caseSensitive)
            if !ranges.isEmpty {
                totalMatches += ranges.count
                matchingLines.append(line.lineNumber)
                countsByLine[line.lineNumber] = ranges.count
            }
        }

        return ViewSourceSearchResult(
            query: query,
            totalMatches: totalMatches,
            matchingLineNumbers: matchingLines,
            matchCountByLine: countsByLine
        )
    }

    /// Returns all non-overlapping string ranges where `query` matches inside `text`.
    public static func matchRanges(
        of query: String,
        in text: String,
        caseSensitive: Bool = false
    ) -> [Range<String.Index>] {
        guard !query.isEmpty, !text.isEmpty else {
            return []
        }
        let options: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        var ranges: [Range<String.Index>] = []
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let found = text.range(of: query, options: options, range: searchStart..<text.endIndex)
        {
            ranges.append(found)
            searchStart = found.upperBound
        }
        return ranges
    }

    /// Single-pass O(n) HTML syntax tokenizer for one line of source code.
    public static func tokenizeHTMLLine(_ line: String) -> [ViewSourceToken] {
        guard !line.isEmpty else {
            return []
        }

        let scanEnd: String.Index
        let overflowSlice: Substring?
        if line.count > maxTokenizedLineLength {
            scanEnd = line.index(line.startIndex, offsetBy: maxTokenizedLineLength)
            overflowSlice = line[scanEnd...]
        } else {
            scanEnd = line.endIndex
            overflowSlice = nil
        }

        var tokens: [ViewSourceToken] = []
        var cursor = line.startIndex

        func appendToken(_ kind: ViewSourceToken.Kind, _ slice: Substring) {
            guard !slice.isEmpty else { return }
            tokens.append(ViewSourceToken(kind: kind, text: String(slice)))
        }

        while cursor < scanEnd {
            let ch = line[cursor]

            if ch == "<" {
                // HTML comment: `<!-- ... -->`
                if line[cursor..<scanEnd].hasPrefix("<!--") {
                    let afterOpen = line.index(cursor, offsetBy: 4)
                    if let closeRange = line.range(of: "-->", range: afterOpen..<scanEnd) {
                        appendToken(.comment, line[cursor..<closeRange.upperBound])
                        cursor = closeRange.upperBound
                    } else {
                        appendToken(.comment, line[cursor..<scanEnd])
                        cursor = scanEnd
                    }
                    continue
                }

                // DOCTYPE declaration: `<!DOCTYPE ...>`
                if line[cursor..<scanEnd].prefix(9).lowercased() == "<!doctype" {
                    if let closeIdx = line[cursor..<scanEnd].firstIndex(of: ">") {
                        let nextIdx = line.index(after: closeIdx)
                        appendToken(.doctype, line[cursor..<nextIdx])
                        cursor = nextIdx
                    } else {
                        appendToken(.doctype, line[cursor..<scanEnd])
                        cursor = scanEnd
                    }
                    continue
                }

                // Opening / closing / self-closing tag: `<tag attr="val">` or `</tag>`
                let bracketStart = cursor
                var tagCursor = line.index(after: cursor)
                if tagCursor < scanEnd && (line[tagCursor] == "/" || line[tagCursor] == "?") {
                    tagCursor = line.index(after: tagCursor)
                }

                if tagCursor < scanEnd && isTagNameStart(line[tagCursor]) {
                    appendToken(.tagBracket, line[bracketStart..<tagCursor])

                    let nameStart = tagCursor
                    while tagCursor < scanEnd && isTagNameContinuation(line[tagCursor]) {
                        tagCursor = line.index(after: tagCursor)
                    }
                    appendToken(.tagName, line[nameStart..<tagCursor])

                    // Parse attributes until `>` or `/>` or end of line.
                    while tagCursor < scanEnd {
                        let curChar = line[tagCursor]
                        if curChar == ">" {
                            let nextIdx = line.index(after: tagCursor)
                            appendToken(.tagBracket, line[tagCursor..<nextIdx])
                            tagCursor = nextIdx
                            break
                        }
                        if curChar == "/" || curChar == "?" {
                            let nextIdx = line.index(after: tagCursor)
                            if nextIdx < scanEnd && line[nextIdx] == ">" {
                                let afterClose = line.index(after: nextIdx)
                                appendToken(.tagBracket, line[tagCursor..<afterClose])
                                tagCursor = afterClose
                                break
                            }
                        }

                        if curChar.isWhitespace {
                            let wsStart = tagCursor
                            while tagCursor < scanEnd && line[tagCursor].isWhitespace {
                                tagCursor = line.index(after: tagCursor)
                            }
                            appendToken(.plain, line[wsStart..<tagCursor])
                            continue
                        }

                        if curChar == "\"" || curChar == "'" {
                            let quote = curChar
                            let valStart = tagCursor
                            tagCursor = line.index(after: tagCursor)
                            while tagCursor < scanEnd && line[tagCursor] != quote {
                                tagCursor = line.index(after: tagCursor)
                            }
                            if tagCursor < scanEnd {
                                tagCursor = line.index(after: tagCursor)
                            }
                            appendToken(.attributeValue, line[valStart..<tagCursor])
                            continue
                        }

                        if curChar == "=" {
                            let eqNext = line.index(after: tagCursor)
                            appendToken(.plain, line[tagCursor..<eqNext])
                            tagCursor = eqNext
                            // Skip whitespace before attribute value.
                            let wsStart = tagCursor
                            while tagCursor < scanEnd && line[tagCursor].isWhitespace {
                                tagCursor = line.index(after: tagCursor)
                            }
                            appendToken(.plain, line[wsStart..<tagCursor])

                            if tagCursor < scanEnd {
                                let valChar = line[tagCursor]
                                if valChar == "\"" || valChar == "'" {
                                    let valStart = tagCursor
                                    tagCursor = line.index(after: tagCursor)
                                    while tagCursor < scanEnd && line[tagCursor] != valChar {
                                        tagCursor = line.index(after: tagCursor)
                                    }
                                    if tagCursor < scanEnd {
                                        tagCursor = line.index(after: tagCursor)
                                    }
                                    appendToken(.attributeValue, line[valStart..<tagCursor])
                                } else if valChar != ">" {
                                    let valStart = tagCursor
                                    while tagCursor < scanEnd
                                        && !line[tagCursor].isWhitespace
                                        && line[tagCursor] != ">"
                                    {
                                        tagCursor = line.index(after: tagCursor)
                                    }
                                    appendToken(.attributeValue, line[valStart..<tagCursor])
                                }
                            }
                            continue
                        }

                        // Attribute name
                        let attrStart = tagCursor
                        while tagCursor < scanEnd
                            && !line[tagCursor].isWhitespace
                            && line[tagCursor] != "="
                            && line[tagCursor] != ">"
                            && line[tagCursor] != "/"
                        {
                            tagCursor = line.index(after: tagCursor)
                        }
                        if attrStart == tagCursor {
                            let nextIdx = line.index(after: tagCursor)
                            appendToken(.plain, line[tagCursor..<nextIdx])
                            tagCursor = nextIdx
                        } else {
                            appendToken(.attributeName, line[attrStart..<tagCursor])
                        }
                    }

                    cursor = tagCursor
                    continue
                }

                // Bare `<` that isn't a valid tag start.
                let nextIdx = line.index(after: cursor)
                appendToken(.plain, line[cursor..<nextIdx])
                cursor = nextIdx
                continue
            }

            if ch == "&" {
                if let semiIdx = findHTMLEntityEnd(in: line, from: cursor, limit: scanEnd) {
                    let afterSemi = line.index(after: semiIdx)
                    appendToken(.entity, line[cursor..<afterSemi])
                    cursor = afterSemi
                    continue
                }
            }

            // Plain text run up to next `<` or `&`.
            let plainStart = cursor
            cursor = line.index(after: cursor)
            while cursor < scanEnd && line[cursor] != "<" && line[cursor] != "&" {
                cursor = line.index(after: cursor)
            }
            appendToken(.plain, line[plainStart..<cursor])
        }

        if let overflowSlice, !overflowSlice.isEmpty {
            appendToken(.plain, overflowSlice)
        }

        return tokens
    }

    /// Builds a syntax-highlighted SwiftUI `AttributedString` for a single source line,
    /// overlaying keyword search highlights when `searchQuery` is non-empty.
    public static func highlightedAttributedString(
        for line: String,
        searchQuery: String = "",
        caseSensitive: Bool = false,
        colorScheme: ColorScheme,
        isCurrentMatchLine: Bool = false
    ) -> AttributedString {
        guard !line.isEmpty else {
            return AttributedString(" ")
        }

        let theme = ViewSourceTheme(colorScheme: colorScheme)
        let tokens = tokenizeHTMLLine(line)
        var attributed = AttributedString()

        for token in tokens {
            var part = AttributedString(token.text)
            part.foregroundColor = theme.color(for: token.kind)
            attributed.append(part)
        }

        if !searchQuery.isEmpty {
            let matchRanges = matchRanges(of: searchQuery, in: line, caseSensitive: caseSensitive)
            let highlightBG = isCurrentMatchLine
                ? theme.activeSearchHighlightBackground
                : theme.searchHighlightBackground
            let highlightFG = theme.searchHighlightForeground
            let totalScalars = attributed.unicodeScalars.count

            for range in matchRanges {
                let scalarStart = line.unicodeScalars.distance(from: line.startIndex, to: range.lowerBound)
                let scalarEnd = line.unicodeScalars.distance(from: line.startIndex, to: range.upperBound)
                guard scalarStart >= 0, scalarEnd <= totalScalars, scalarStart < scalarEnd else {
                    continue
                }
                let attrStart = attributed.unicodeScalars.index(attributed.startIndex, offsetBy: scalarStart)
                let attrEnd = attributed.unicodeScalars.index(attributed.startIndex, offsetBy: scalarEnd)
                if attrStart < attrEnd {
                    attributed[attrStart..<attrEnd].backgroundColor = highlightBG
                    attributed[attrStart..<attrEnd].foregroundColor = highlightFG
                }
            }
        }

        return attributed
    }

    // MARK: - Character Helpers

    private static func isTagNameStart(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch == "!")
    }

    private static func isTagNameContinuation(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == ":")
    }

    private static func findHTMLEntityEnd(
        in line: String,
        from ampersandIndex: String.Index,
        limit: String.Index
    ) -> String.Index? {
        var idx = line.index(after: ampersandIndex)
        var scanned = 0
        let maxEntityBodyLength = 12
        while idx < limit && scanned < maxEntityBodyLength {
            let ch = line[idx]
            if ch == ";" {
                return scanned > 0 ? idx : nil
            }
            if !(ch.isASCII && (ch.isLetter || ch.isNumber || ch == "#")) {
                return nil
            }
            idx = line.index(after: idx)
            scanned += 1
        }
        return nil
    }
}

// MARK: - Developer Shortcuts Routing

/// Unified macOS Brave/Chrome developer & page-output keyboard shortcut actions.
public enum DeveloperShortcutAction: String, Sendable, CaseIterable, Identifiable, Hashable {
    /// `⌥⌘I` — Toggle Developer Tools.
    case toggleDevTools
    /// `⌥⌘J` — Open Developer Tools directly on Console.
    case openConsole
    /// `⌘⇧C` — Inspect Element picker mode.
    case inspectElement
    /// `⌘⇧M` — Toggle Mobile / Responsive Device Toolbar.
    case toggleDeviceToolbar
    /// `⌥⌘U` — View Page Source (`view-source:`).
    case viewPageSource
    /// `⌘P` — Print current page.
    case printPage
    /// `⌘S` — Save current page as HTML.
    case savePage

    public var id: String { rawValue }

    /// Normalized lowercase key character matching `NSEvent.charactersIgnoringModifiers`.
    public var keyEquivalent: String {
        switch self {
        case .toggleDevTools:
            return "i"
        case .openConsole:
            return "j"
        case .inspectElement:
            return "c"
        case .toggleDeviceToolbar:
            return "m"
        case .viewPageSource:
            return "u"
        case .printPage:
            return "p"
        case .savePage:
            return "s"
        }
    }

    /// Exact macOS modifier flags required to trigger this developer action.
    public var modifierFlags: NSEvent.ModifierFlags {
        switch self {
        case .toggleDevTools:
            return [.option, .command]
        case .openConsole:
            return [.option, .command]
        case .inspectElement:
            return [.command, .shift]
        case .toggleDeviceToolbar:
            return [.command, .shift]
        case .viewPageSource:
            return [.option, .command]
        case .printPage:
            return [.command]
        case .savePage:
            return [.command]
        }
    }

    /// Canonical macOS shortcut glyph display string (e.g. `"⌥⌘I"`, `"⌘⇧C"`).
    public var displayShortcut: String {
        switch self {
        case .toggleDevTools:
            return "⌥⌘I"
        case .openConsole:
            return "⌥⌘J"
        case .inspectElement:
            return "⌘⇧C"
        case .toggleDeviceToolbar:
            return "⌘⇧M"
        case .viewPageSource:
            return "⌥⌘U"
        case .printPage:
            return "⌘P"
        case .savePage:
            return "⌘S"
        }
    }

    /// Localized display name in the currently active `PrismL10n.currentLanguage`.
    public var localizedTitle: String {
        title(for: PrismL10n.currentLanguage)
    }

    /// Localized display name for a specific `PrismLanguage`.
    public func title(for language: PrismLanguage) -> String {
        switch self {
        case .toggleDevTools:
            return ViewSourceL10n.t("dev_shortcut.toggle_devtools", language: language)
        case .openConsole:
            return ViewSourceL10n.t("dev_shortcut.open_console", language: language)
        case .inspectElement:
            return ViewSourceL10n.t("dev_shortcut.inspect_element", language: language)
        case .toggleDeviceToolbar:
            return ViewSourceL10n.t("dev_shortcut.toggle_device_toolbar", language: language)
        case .viewPageSource:
            return ViewSourceL10n.t("dev_shortcut.view_page_source", language: language)
        case .printPage:
            return ViewSourceL10n.t("dev_shortcut.print_page", language: language)
        case .savePage:
            return ViewSourceL10n.t("dev_shortcut.save_page", language: language)
        }
    }

    /// Corresponding existing `BrowserMenuActions` selector when directly wired to the menu bar.
    public var menuActionSelector: Selector? {
        switch self {
        case .toggleDevTools:
            return #selector(BrowserMenuActions.prismOpenDevTools(_:))
        case .viewPageSource:
            return #selector(BrowserMenuActions.prismViewPageSource(_:))
        case .printPage:
            return #selector(BrowserMenuActions.prismPrintPage(_:))
        case .savePage:
            return #selector(BrowserMenuActions.prismSavePageAs(_:))
        case .openConsole, .inspectElement, .toggleDeviceToolbar:
            return nil
        }
    }
}

/// Deterministic macOS keyboard shortcut matcher for Brave/Chrome developer actions.
///
/// Always normalizes modifier flags to the 4 core shortcut modifiers (`.command`, `.option`,
/// `.shift`, `.control`) so unrelated flags like `.capsLock`, `.numericPad`, or `.function`
/// never break shortcut matching, while preventing collisions such as `⌘C` vs `⌘⇧C`.
public struct DeveloperShortcutMatcher: Sendable {
    /// Relevant modifier mask considered during exact shortcut matching.
    public static let relevantModifierMask: NSEvent.ModifierFlags = [
        .command,
        .option,
        .shift,
        .control,
    ]

    public init() {}

    /// Matches a key character (typically `event.charactersIgnoringModifiers`) and modifier flags
    /// against all 7 standard macOS developer shortcuts.
    public static func match(
        key: String,
        modifiers: NSEvent.ModifierFlags
    ) -> DeveloperShortcutAction? {
        let normalizedKey = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalizedKey.count == 1 else {
            return nil
        }

        let activeModifiers = modifiers.intersection(relevantModifierMask)

        for action in DeveloperShortcutAction.allCases {
            if action.keyEquivalent == normalizedKey && action.modifierFlags == activeModifiers {
                return action
            }
        }
        return nil
    }

    /// Matches a live AppKit `NSEvent` (key-down only) using `charactersIgnoringModifiers`
    /// so Option-modified shortcuts (`⌥⌘I`, `⌥⌘J`, `⌥⌘U`) resolve reliably regardless of keyboard layout.
    public static func match(event: NSEvent) -> DeveloperShortcutAction? {
        guard event.type == .keyDown else {
            return nil
        }
        let rawKey = event.charactersIgnoringModifiers ?? event.characters ?? ""
        return match(key: rawKey, modifiers: event.modifierFlags)
    }

    /// Instance convenience wrapper delegating to `Self.match(key:modifiers:)`.
    public func match(
        key: String,
        modifiers: NSEvent.ModifierFlags
    ) -> DeveloperShortcutAction? {
        Self.match(key: key, modifiers: modifiers)
    }

    /// Instance convenience wrapper delegating to `Self.match(event:)`.
    public func match(event: NSEvent) -> DeveloperShortcutAction? {
        Self.match(event: event)
    }
}

// MARK: - Native High-Performance View-Source Page (`ViewSourcePageView`)

/// Pure native SwiftUI HTML Source Viewer rendered for `view-source:http(s)://...` tabs.
///
/// Features:
/// - Light & Dark Brave Nala / Chromium DevTools syntax themes
/// - Progressive chunked rendering (`chunkLineLimit`) to prevent UI freezes on large files
/// - Monospaced right-aligned line numbers with divider gutter
/// - Real-time keyword search with hit counter, match navigation, and inline highlighting
/// - One-click copy of full source text
/// - Word wrap toggle & "Open in Original Tab" action
/// - Supports live `TabItem.fetchPageSource` or SSRF-hardened cookie-free async network fetch
@MainActor
public struct ViewSourcePageView: View {
    public let sourceURL: String
    public let initialSource: String?
    public let sourceTab: TabItem?
    public let chunkLineLimit: Int
    public let sourceLoader: (@Sendable (String) async -> Result<ViewSourceFetchResult, ViewSourceFetchError>)?
    public let onOpenOriginalURL: (String) -> Void
    public let onCopySource: ((String) -> Void)?

    @ObservedObject private var localization = BrowserLocalization.shared
    @Environment(\.colorScheme) private var colorScheme

    @State private var fullSourceText: String = ""
    @State private var displaySourceText: String = ""
    @State private var isDisplayTruncated: Bool = false
    @State private var lines: [ViewSourceLine] = []
    @State private var visibleLineCount: Int = ViewSourceDocumentProcessor.defaultChunkLineLimit
    @State private var isLoading: Bool = false
    @State private var loadErrorMessage: String?
    @State private var loadedFromActiveTab: Bool = false
    @State private var sourceByteCount: Int = 0

    @State private var searchQuery: String = ""
    @State private var isCaseSensitiveSearch: Bool = false
    @State private var activeMatchIndex: Int = 0
    @State private var isWordWrapEnabled: Bool = true
    @State private var didJustCopy: Bool = false
    @State private var loadRevision: Int = 0

    @FocusState private var isSearchFocused: Bool

    private var theme: ViewSourceTheme {
        ViewSourceTheme(colorScheme: colorScheme)
    }

    /// Validated `http://` or `https://` target URL extracted from `sourceURL`.
    public var resolvedTargetURL: String? {
        if let extracted = ViewSourceURLHelper.extractTargetURL(from: sourceURL) {
            return extracted
        }
        if let wrapped = ViewSourceURLHelper.makeViewSourceURL(for: sourceURL),
           let extracted = ViewSourceURLHelper.extractTargetURL(from: wrapped)
        {
            return extracted
        }
        return nil
    }

    public init(
        sourceURL: String,
        initialSource: String? = nil,
        sourceTab: TabItem? = nil,
        chunkLineLimit: Int = ViewSourceDocumentProcessor.defaultChunkLineLimit,
        sourceLoader: (@Sendable (String) async -> Result<ViewSourceFetchResult, ViewSourceFetchError>)? = nil,
        onOpenOriginalURL: @escaping (String) -> Void = { _ in },
        onCopySource: ((String) -> Void)? = nil
    ) {
        self.sourceURL = sourceURL
        self.initialSource = initialSource
        self.sourceTab = sourceTab
        self.chunkLineLimit = max(50, chunkLineLimit)
        self.sourceLoader = sourceLoader
        self.onOpenOriginalURL = onOpenOriginalURL
        self.onCopySource = onCopySource
    }

    private var searchResult: ViewSourceSearchResult {
        ViewSourceDocumentProcessor.search(
            searchQuery,
            in: lines,
            caseSensitive: isCaseSensitiveSearch
        )
    }

    private var currentHighlightedLineNumber: Int? {
        let matching = searchResult.matchingLineNumbers
        guard !matching.isEmpty else { return nil }
        let safeIndex = min(max(0, activeMatchIndex), matching.count - 1)
        return matching[safeIndex]
    }

    private var visibleLines: ArraySlice<ViewSourceLine> {
        let count = min(lines.count, visibleLineCount)
        return lines.prefix(count)
    }

    private var remainingLineCount: Int {
        max(0, lines.count - visibleLines.count)
    }

    private var lineNumberGutterWidth: CGFloat {
        let digits = max(3, String(max(1, lines.count)).count)
        return CGFloat(digits) * 8.5 + 20
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerToolbar
            searchAndStatusBar

            if let loadErrorMessage {
                errorStateView(message: loadErrorMessage)
            } else if isLoading && lines.isEmpty {
                loadingStateView
            } else if lines.isEmpty {
                emptyStateView
            } else {
                sourceCodeBody
            }
        }
        .background(theme.canvasBackground)
        .frame(minWidth: 620, minHeight: 380)
        .task(id: "\(sourceURL)#\(loadRevision)") {
            await performSourceLoad()
        }
        .onChange(of: searchQuery) { _, _ in
            activeMatchIndex = 0
            ensureCurrentMatchVisible()
        }
        .onChange(of: isCaseSensitiveSearch) { _, _ in
            activeMatchIndex = 0
            ensureCurrentMatchVisible()
        }
    }

    // MARK: - Top Header Toolbar

    private var headerToolbar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(theme.accentPeriwinkle.opacity(0.18))
                        .frame(width: 28, height: 28)
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.accentPeriwinkle)
                }

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(ViewSourceL10n.t("view_source.title", language: localization.currentLanguage))
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(theme.primaryText)

                        if loadedFromActiveTab {
                            Text(ViewSourceL10n.t("view_source.badge.live_tab", language: localization.currentLanguage))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(theme.accentPeriwinkle)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(theme.accentPeriwinkle.opacity(0.14))
                                .clipShape(Capsule())
                        }
                    }

                    Text(resolvedTargetURL ?? sourceURL)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(theme.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                toolbarToggleButton(
                    symbol: "text.word.spacing",
                    title: ViewSourceL10n.t("view_source.word_wrap", language: localization.currentLanguage),
                    isActive: isWordWrapEnabled
                ) {
                    isWordWrapEnabled.toggle()
                }

                toolbarActionButton(
                    symbol: didJustCopy ? "checkmark" : "doc.on.doc",
                    title: didJustCopy
                        ? ViewSourceL10n.t("view_source.copied", language: localization.currentLanguage)
                        : ViewSourceL10n.t("view_source.copy_all", language: localization.currentLanguage),
                    isDisabled: fullSourceText.isEmpty
                ) {
                    copyFullSourceToPasteboard()
                }

                toolbarActionButton(
                    symbol: "arrow.clockwise",
                    title: ViewSourceL10n.t("view_source.reload", language: localization.currentLanguage),
                    isDisabled: isLoading || resolvedTargetURL == nil
                ) {
                    loadRevision += 1
                }

                Button {
                    if let target = resolvedTargetURL {
                        onOpenOriginalURL(target)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(ViewSourceL10n.t("view_source.open_original", language: localization.currentLanguage))
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(Capsule().fill(theme.accentButtonPurple))
                    .opacity(resolvedTargetURL == nil ? 0.45 : 1.0)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(resolvedTargetURL == nil)
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 58)
        .background(theme.headerBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(theme.divider)
                .frame(height: 1)
        }
    }

    // MARK: - Search & Metrics Bar

    private var searchAndStatusBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.secondaryText)

                TextField(
                    ViewSourceL10n.t("view_source.search_placeholder", language: localization.currentLanguage),
                    text: $searchQuery
                )
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundStyle(theme.primaryText)
                .focused($isSearchFocused)
                .onSubmit {
                    stepToNextMatch()
                }

                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.secondaryText)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: 340, minHeight: 30, maxHeight: 30)
            .background(theme.searchFieldBackground)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        isSearchFocused ? theme.accentPeriwinkle.opacity(0.75) : theme.searchFieldBorder,
                        lineWidth: 1
                    )
            )

            Button {
                isCaseSensitiveSearch.toggle()
            } label: {
                Text("Aa")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(isCaseSensitiveSearch ? theme.accentPeriwinkle : theme.secondaryText)
                    .frame(width: 28, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isCaseSensitiveSearch ? theme.accentPeriwinkle.opacity(0.16) : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(theme.outlineButtonBorder, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .help(ViewSourceL10n.t("view_source.case_sensitive", language: localization.currentLanguage))

            if !searchQuery.isEmpty {
                let result = searchResult
                Text(
                    result.hasMatches
                        ? "\(min(activeMatchIndex + 1, result.matchingLineCount))/\(result.matchingLineCount) (\(result.totalMatches))"
                        : ViewSourceL10n.t("view_source.no_matches", language: localization.currentLanguage)
                )
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(result.hasMatches ? theme.accentPeriwinkle : theme.secondaryText)

                HStack(spacing: 4) {
                    matchStepperButton(symbol: "chevron.up", disabled: !result.hasMatches) {
                        stepToPreviousMatch()
                    }
                    matchStepperButton(symbol: "chevron.down", disabled: !result.hasMatches) {
                        stepToNextMatch()
                    }
                }
            }

            Spacer(minLength: 8)

            if !lines.isEmpty {
                HStack(spacing: 10) {
                    Text(
                        ViewSourceL10n.t(
                            "view_source.metrics.lines",
                            language: localization.currentLanguage,
                            replacing: ["shown": "\(visibleLines.count)", "total": "\(lines.count)"]
                        )
                    )
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(theme.secondaryText)

                    Text("•")
                        .foregroundStyle(theme.secondaryText.opacity(0.5))

                    Text(ByteCountFormatter.string(fromByteCount: Int64(sourceByteCount), countStyle: .file))
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(theme.secondaryText)
                }
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 44)
        .background(theme.subHeaderBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(theme.divider)
                .frame(height: 1)
        }
    }

    // MARK: - Code Viewport

    private var sourceCodeBody: some View {
        ScrollViewReader { proxy in
            Group {
                if isWordWrapEnabled {
                    ScrollView(.vertical, showsIndicators: true) {
                        codeLinesContent
                    }
                } else {
                    ScrollView([.vertical, .horizontal], showsIndicators: true) {
                        codeLinesContent
                            .frame(minWidth: 620, alignment: .leading)
                    }
                }
            }
            .onChange(of: currentHighlightedLineNumber) { _, targetLine in
                guard let targetLine else { return }
                withAnimation(.easeInOut(duration: 0.16)) {
                    proxy.scrollTo(targetLine, anchor: .center)
                }
            }
        }
    }

    private var codeLinesContent: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            if isDisplayTruncated {
                truncationNoticeBanner
            }

            ForEach(visibleLines) { line in
                let isCurrentMatch = (currentHighlightedLineNumber == line.lineNumber)
                let lineHasSearchHit = (searchResult.matchCountByLine[line.lineNumber] ?? 0) > 0

                HStack(alignment: .top, spacing: 0) {
                    Text("\(line.lineNumber)")
                        .font(.system(size: 12, design: .monospaced).monospacedDigit())
                        .foregroundStyle(isCurrentMatch ? theme.accentPeriwinkle : theme.lineNumberText)
                        .frame(width: lineNumberGutterWidth, alignment: .trailing)
                        .padding(.trailing, 12)
                        .padding(.vertical, 1.5)
                        .background(theme.gutterBackground)

                    Rectangle()
                        .fill(theme.divider)
                        .frame(width: 1)

                    Text(
                        ViewSourceDocumentProcessor.highlightedAttributedString(
                            for: line.text,
                            searchQuery: searchQuery,
                            caseSensitive: isCaseSensitiveSearch,
                            colorScheme: colorScheme,
                            isCurrentMatchLine: isCurrentMatch
                        )
                    )
                    .font(.system(size: 12.5, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(isWordWrapEnabled ? nil : 1)
                    .fixedSize(horizontal: !isWordWrapEnabled, vertical: true)
                    .frame(maxWidth: isWordWrapEnabled ? .infinity : nil, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 1.5)
                }
                .id(line.lineNumber)
                .background(
                    isCurrentMatch
                        ? theme.currentMatchRowBackground
                        : (lineHasSearchHit ? theme.matchRowBackground : Color.clear)
                )
            }

            if remainingLineCount > 0 {
                progressiveLoadFooter
            }
        }
        .padding(.vertical, 6)
    }

    private var truncationNoticeBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(theme.warningTint)
            Text(ViewSourceL10n.t("view_source.truncated_notice", language: localization.currentLanguage))
                .font(.system(size: 12))
                .foregroundStyle(theme.primaryText)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(theme.warningTint.opacity(0.12))
    }

    private var progressiveLoadFooter: some View {
        HStack(spacing: 12) {
            Text(
                ViewSourceL10n.t(
                    "view_source.remaining_lines",
                    language: localization.currentLanguage,
                    replacing: ["count": "\(remainingLineCount)"]
                )
            )
            .font(.system(size: 12).monospacedDigit())
            .foregroundStyle(theme.secondaryText)

            toolbarActionButton(
                symbol: "arrow.down.circle",
                title: ViewSourceL10n.t(
                    "view_source.load_more",
                    language: localization.currentLanguage,
                    replacing: ["count": "\(min(chunkLineLimit, remainingLineCount))"]
                ),
                isDisabled: false
            ) {
                visibleLineCount = min(lines.count, visibleLineCount + chunkLineLimit)
            }

            toolbarActionButton(
                symbol: "list.bullet.rectangle",
                title: ViewSourceL10n.t("view_source.show_all", language: localization.currentLanguage),
                isDisabled: false
            ) {
                visibleLineCount = lines.count
            }

            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(theme.subHeaderBackground)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(theme.divider)
                .frame(height: 1)
        }
    }

    // MARK: - Loading / Empty / Error States

    private var loadingStateView: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.regular)
            Text(ViewSourceL10n.t("view_source.loading", language: localization.currentLanguage))
                .font(.system(size: 13))
                .foregroundStyle(theme.secondaryText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyStateView: some View {
        VStack(spacing: 10) {
            Image(systemName: "doc.text")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(theme.secondaryText)
            Text(ViewSourceL10n.t("view_source.empty", language: localization.currentLanguage))
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(theme.primaryText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorStateView(message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "shield.lefthalf.filled.slash")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(theme.errorTint)

            Text(ViewSourceL10n.t("view_source.error.heading", language: localization.currentLanguage))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.primaryText)

            Text(message)
                .font(.system(size: 12.5))
                .foregroundStyle(theme.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)

            HStack(spacing: 10) {
                if resolvedTargetURL != nil {
                    toolbarActionButton(
                        symbol: "arrow.clockwise",
                        title: ViewSourceL10n.t("view_source.retry", language: localization.currentLanguage),
                        isDisabled: false
                    ) {
                        loadRevision += 1
                    }
                }
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Small Controls

    private func toolbarActionButton(
        symbol: String,
        title: String,
        isDisabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 11.5, weight: .medium))
                Text(title)
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(theme.primaryText)
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background(Capsule().fill(Color.clear))
            .overlay(
                Capsule()
                    .stroke(theme.outlineButtonBorder, lineWidth: 1)
            )
            .opacity(isDisabled ? 0.45 : 1.0)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
    }

    private func toolbarToggleButton(
        symbol: String,
        title: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 11.5, weight: .medium))
                Text(title)
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(isActive ? theme.accentPeriwinkle : theme.primaryText)
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background(
                Capsule()
                    .fill(isActive ? theme.accentPeriwinkle.opacity(0.14) : Color.clear)
            )
            .overlay(
                Capsule()
                    .stroke(
                        isActive ? theme.accentPeriwinkle.opacity(0.65) : theme.outlineButtonBorder,
                        lineWidth: 1
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func matchStepperButton(
        symbol: String,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.primaryText)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(theme.outlineButtonBorder, lineWidth: 1)
                )
                .opacity(disabled ? 0.4 : 1.0)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    // MARK: - Actions & Async Loading

    private func performSourceLoad() async {
        loadErrorMessage = nil

        guard let targetURL = resolvedTargetURL else {
            applySourceText("", fromActiveTab: false, byteCount: 0)
            loadErrorMessage = ViewSourceFetchError.invalidURL.localizedDescription
            return
        }

        if let initialSource, loadRevision == 0 {
            applySourceText(
                initialSource,
                fromActiveTab: sourceTab != nil,
                byteCount: initialSource.utf8.count
            )
            return
        }

        isLoading = true
        let result: Result<ViewSourceFetchResult, ViewSourceFetchError>
        if let sourceLoader {
            result = await sourceLoader(targetURL)
        } else {
            result = await ViewSourceFetcher.fetchSource(
                for: targetURL,
                preferredTab: sourceTab,
                fallbackToNetwork: true
            )
        }
        isLoading = false

        switch result {
        case .success(let fetched):
            applySourceText(
                fetched.sourceText,
                fromActiveTab: fetched.fromActiveTab,
                byteCount: fetched.byteCount
            )
        case .failure(let error):
            applySourceText("", fromActiveTab: false, byteCount: 0)
            loadErrorMessage = error.localizedDescription
        }
    }

    private func applySourceText(_ raw: String, fromActiveTab: Bool, byteCount: Int) {
        fullSourceText = raw
        loadedFromActiveTab = fromActiveTab
        sourceByteCount = byteCount

        if raw.count > ViewSourceDocumentProcessor.maxDisplayCharacters {
            displaySourceText = String(raw.prefix(ViewSourceDocumentProcessor.maxDisplayCharacters))
            isDisplayTruncated = true
        } else {
            displaySourceText = raw
            isDisplayTruncated = false
        }

        let split = ViewSourceDocumentProcessor.splitLines(displaySourceText)
        lines = split
        visibleLineCount = min(split.count, chunkLineLimit)
        activeMatchIndex = 0
    }

    private func stepToNextMatch() {
        let count = searchResult.matchingLineCount
        guard count > 0 else { return }
        activeMatchIndex = (activeMatchIndex + 1) % count
        ensureCurrentMatchVisible()
    }

    private func stepToPreviousMatch() {
        let count = searchResult.matchingLineCount
        guard count > 0 else { return }
        activeMatchIndex = (activeMatchIndex - 1 + count) % count
        ensureCurrentMatchVisible()
    }

    private func ensureCurrentMatchVisible() {
        guard let lineNumber = currentHighlightedLineNumber else { return }
        if lineNumber > visibleLineCount {
            visibleLineCount = min(lines.count, lineNumber + chunkLineLimit)
        }
    }

    private func copyFullSourceToPasteboard() {
        guard !fullSourceText.isEmpty else { return }
        if let onCopySource {
            onCopySource(fullSourceText)
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(fullSourceText, forType: .string)
        }

        didJustCopy = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            didJustCopy = false
        }
    }
}

// MARK: - Private Brave Nala / DevTools Syntax Theme

private struct ViewSourceTheme {
    let colorScheme: ColorScheme

    var isDark: Bool { colorScheme == .dark }

    var headerBackground: Color {
        isDark ? Color(viewSourceHex: 0x17181C) : Color(viewSourceHex: 0xF8F9FA)
    }

    var subHeaderBackground: Color {
        isDark ? Color(viewSourceHex: 0x141519) : Color(viewSourceHex: 0xF1F3F5)
    }

    var canvasBackground: Color {
        isDark ? Color(viewSourceHex: 0x111215) : Color(viewSourceHex: 0xFFFFFF)
    }

    var gutterBackground: Color {
        isDark ? Color(viewSourceHex: 0x16171B) : Color(viewSourceHex: 0xF6F7F9)
    }

    var divider: Color {
        isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
    }

    var primaryText: Color {
        isDark ? Color.white.opacity(0.92) : Color(viewSourceHex: 0x1C1E26)
    }

    var secondaryText: Color {
        isDark ? Color.white.opacity(0.60) : Color(viewSourceHex: 0x5E6472)
    }

    var lineNumberText: Color {
        isDark ? Color.white.opacity(0.38) : Color(viewSourceHex: 0x8A909E)
    }

    var accentPeriwinkle: Color {
        isDark ? Color(viewSourceHex: 0x95A2FF) : Color(viewSourceHex: 0x4C54D2)
    }

    var accentButtonPurple: Color {
        Color(viewSourceHex: 0x737ADE)
    }

    var searchFieldBackground: Color {
        isDark ? Color(viewSourceHex: 0x131418) : Color(viewSourceHex: 0xFFFFFF)
    }

    var searchFieldBorder: Color {
        isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.15)
    }

    var outlineButtonBorder: Color {
        isDark ? Color.white.opacity(0.22) : Color.black.opacity(0.20)
    }

    var warningTint: Color {
        isDark ? Color(viewSourceHex: 0xF5B942) : Color(viewSourceHex: 0xB86E00)
    }

    var errorTint: Color {
        Color(viewSourceHex: 0xFF6B6B)
    }

    var searchHighlightBackground: Color {
        isDark ? Color(viewSourceHex: 0x6B5418) : Color(viewSourceHex: 0xFFF1A8)
    }

    var activeSearchHighlightBackground: Color {
        isDark ? Color(viewSourceHex: 0xE59624) : Color(viewSourceHex: 0xFFAE33)
    }

    var searchHighlightForeground: Color {
        isDark ? Color.white : Color(viewSourceHex: 0x1C1E26)
    }

    var matchRowBackground: Color {
        isDark ? Color.white.opacity(0.03) : Color(viewSourceHex: 0xFFFBE6)
    }

    var currentMatchRowBackground: Color {
        isDark ? Color(viewSourceHex: 0x2A2D45).opacity(0.55) : Color(viewSourceHex: 0xEBF0FF)
    }

    func color(for kind: ViewSourceToken.Kind) -> Color {
        switch kind {
        case .plain:
            return primaryText
        case .tagBracket:
            return isDark ? Color(viewSourceHex: 0x8C95A6) : Color(viewSourceHex: 0x6B7280)
        case .tagName:
            return isDark ? Color(viewSourceHex: 0x7DC4FF) : Color(viewSourceHex: 0x881280)
        case .attributeName:
            return isDark ? Color(viewSourceHex: 0x9BE0B0) : Color(viewSourceHex: 0x994500)
        case .attributeValue:
            return isDark ? Color(viewSourceHex: 0xF28B82) : Color(viewSourceHex: 0x1A1AA6)
        case .comment:
            return isDark ? Color(viewSourceHex: 0x7A8494) : Color(viewSourceHex: 0x236E25)
        case .doctype:
            return isDark ? Color(viewSourceHex: 0xC4B5FD) : Color(viewSourceHex: 0x6D28D9)
        case .entity:
            return isDark ? Color(viewSourceHex: 0xFCD34D) : Color(viewSourceHex: 0xB45309)
        }
    }
}

private extension Color {
    init(viewSourceHex hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

// MARK: - Self-Contained Four-Language Localization (zh-TW / zh-CN / en / ja)

private enum ViewSourceL10n: Sendable {
    private struct Entry: Sendable {
        let zhHant: String
        let zhHans: String
        let en: String
        let ja: String

        init(_ zhHant: String, _ zhHans: String, _ en: String, _ ja: String) {
            self.zhHant = zhHant
            self.zhHans = zhHans
            self.en = en
            self.ja = ja
        }

        func value(for language: PrismLanguage) -> String {
            switch language {
            case .zhHant: return zhHant
            case .zhHans: return zhHans
            case .english: return en
            case .japanese: return ja
            }
        }
    }

    private static let catalog: [String: Entry] = [
        "view_source.title": Entry("網頁原始碼", "网页源代码", "Page Source", "ページのソース"),
        "view_source.badge.live_tab": Entry("即時分頁", "实时标签页", "Live Tab", "ライブタブ"),
        "view_source.word_wrap": Entry("自動換行", "自动换行", "Word Wrap", "折り返し"),
        "view_source.copy_all": Entry("複製全部", "复制全部", "Copy All", "すべてコピー"),
        "view_source.copied": Entry("已複製", "已复制", "Copied", "コピー済み"),
        "view_source.reload": Entry("重新整理", "刷新", "Reload", "再読み込み"),
        "view_source.open_original": Entry("在原始分頁開啟", "在原始标签页打开", "Open Original Page", "元のページを開く"),
        "view_source.search_placeholder": Entry("搜尋原始碼關鍵字…", "搜索源代码关键字…", "Find in source…", "ソース内を検索…"),
        "view_source.case_sensitive": Entry("區分大小寫", "区分大小写", "Match Case", "大文字と小文字を区別"),
        "view_source.no_matches": Entry("0 筆相符", "0 项匹配", "No matches", "一致なし"),
        "view_source.metrics.lines": Entry("顯示 {shown} / {total} 行", "显示 {shown} / {total} 行", "{shown} / {total} lines", "{shown} / {total} 行"),
        "view_source.remaining_lines": Entry("尚有 {count} 行未展開（已限流以維持流暢）", "还有 {count} 行未展开（已限流以维持流畅）", "{count} more lines hidden for smooth performance", "残り {count} 行（パフォーマンス保護のため段階表示）"),
        "view_source.load_more": Entry("載入下 {count} 行", "加载下 {count} 行", "Load Next {count}", "次の {count} 行を読み込む"),
        "view_source.show_all": Entry("顯示全部", "显示全部", "Show All", "すべて表示"),
        "view_source.truncated_notice": Entry("檔案過大，已限制畫面顯示字元數；「複製全部」仍可複製完整原始碼。", "文件过大，已限制画面显示字符数；「复制全部」仍可复制完整源代码。", "Large source truncated for display; Copy All still copies the complete source.", "ファイルが大きいため表示を制限しています。「すべてコピー」で全文をコピーできます。"),
        "view_source.loading": Entry("正在取得網頁原始碼…", "正在获取网页源代码…", "Loading page source…", "ページのソースを読み込み中…"),
        "view_source.empty": Entry("此頁面沒有可顯示的原始碼內容。", "此页面没有可显示的源代码内容。", "This page has no source content to display.", "表示できるソースコードがありません。"),
        "view_source.error.heading": Entry("無法檢視網頁原始碼", "无法查看网页源代码", "Unable to View Page Source", "ページのソースを表示できません"),
        "view_source.retry": Entry("重試", "重试", "Retry", "再試行"),
        "view_source.error.invalid_url": Entry("僅支援合法的 http:// 或 https:// 網頁網址。", "仅支持合法的 http:// 或 https:// 网页网址。", "Only valid http:// or https:// page URLs are supported.", "有効な http:// または https:// URL のみ対応しています。"),
        "view_source.error.unsupported_scheme": Entry("已拒絕不安全的網址協定：{scheme}:", "已拒绝不安全的网址协议：{scheme}:", "Blocked unsupported URL scheme: {scheme}:", "許可されていない URL スキームを拒否しました: {scheme}:"),
        "view_source.error.ssrf_blocked": Entry("基於安全防護（SSRF），已阻擋對本機或內部網段主機「{host}」的背景抓取。", "基于安全防护（SSRF），已阻止对本地或内部网段主机「{host}」的后台抓取。", "Blocked background fetch to private or loopback host \"{host}\" (SSRF protection).", "SSRF 保護によりローカルまたはプライベートホスト「{host}」への取得をブロックしました。"),
        "view_source.error.redirect_blocked": Entry("已阻擋指向不安全或內部網段「{host}」的重導向。", "已阻止指向不安全或内部网段「{host}」的重定向。", "Blocked redirect to unsafe or private host \"{host}\".", "安全でないホストまたは内部ホスト「{host}」へのリダイレクトをブロックしました。"),
        "view_source.error.http_status": Entry("伺服器回應錯誤狀態碼：HTTP {code}", "服务器返回错误状态码：HTTP {code}", "Server returned HTTP {code}", "サーバーがエラーを返しました: HTTP {code}"),
        "view_source.error.too_large": Entry("原始碼超過大小上限（{mb} MB）。", "源代码超过大小上限（{mb} MB）。", "Page source exceeded the {mb} MB safety limit.", "ソースサイズが上限（{mb} MB）を超えています。"),
        "view_source.error.network": Entry("網路抓取失敗：{detail}", "网络抓取失败：{detail}", "Network fetch failed: {detail}", "ネットワーク取得に失敗しました: {detail}"),
        "view_source.error.decoding": Entry("無法解碼網頁文字內容。", "无法解码网页文本内容。", "Unable to decode response as text.", "レスポンスをテキストとしてデコードできませんでした。"),
        "view_source.error.tab_unavailable": Entry("目前分頁無法提供原始碼。", "当前标签页无法提供源代码。", "Active tab source is unavailable.", "アクティブなタブからソースを取得できません。"),

        // Developer Shortcuts
        "dev_shortcut.toggle_devtools": Entry("切換開發人員工具", "切换开发者工具", "Toggle Developer Tools", "デベロッパーツールを切り替え"),
        "dev_shortcut.open_console": Entry("開啟主控台 (Console)", "打开控制台 (Console)", "Open JavaScript Console", "JavaScript コンソールを開く"),
        "dev_shortcut.inspect_element": Entry("選取元素檢查", "选择元素检查", "Inspect Element", "要素を検証"),
        "dev_shortcut.toggle_device_toolbar": Entry("切換行動裝置模擬工具列", "切换移动设备模拟工具栏", "Toggle Device Toolbar", "デバイスツールバーを切り替え"),
        "dev_shortcut.view_page_source": Entry("檢視網頁原始碼", "查看网页源代码", "View Page Source", "ページのソースを表示"),
        "dev_shortcut.print_page": Entry("列印網頁", "打印网页", "Print Page", "ページをプリント"),
        "dev_shortcut.save_page": Entry("將網頁另存為…", "将网页另存为…", "Save Page As…", "ページを別名で保存…"),
    ]

    static func t(_ key: String, language: PrismLanguage? = nil) -> String {
        let lang = language ?? PrismL10n.currentLanguage
        return catalog[key]?.value(for: lang) ?? key
    }

    static func t(
        _ key: String,
        language: PrismLanguage? = nil,
        replacing replacements: [String: String]
    ) -> String {
        var resolved = t(key, language: language)
        for (placeholder, value) in replacements {
            resolved = resolved.replacingOccurrences(of: "{\(placeholder)}", with: value)
        }
        return resolved
    }
}
