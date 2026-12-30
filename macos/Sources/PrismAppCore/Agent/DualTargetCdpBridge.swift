import AppKit
import CefBridge
import Foundation
import os
import PrismCoreService

// MARK: - Canonical Target Constants & Host Provider Contract

/// Canonical target identifiers matching `contracts/uniffi/prism_core.udl` and Rust `prism-core`.
public enum DualTargetConstants {
    public static let activeTabTargetID = "@active_tab"
    public static let sidePanelTargetID = "@sidepanel"
}

/// Immutable point-in-time snapshot of a live browser host (MainTab or SidePanel).
public struct DualTargetHostSnapshot: Sendable, Equatable, Hashable {
    public let targetID: String
    public let kind: TargetKind
    public let url: String
    public let title: String
    public let isActive: Bool
    public let aiReadEnabled: Bool
    public let isTornDown: Bool

    public init(
        targetID: String,
        kind: TargetKind,
        url: String,
        title: String,
        isActive: Bool,
        aiReadEnabled: Bool = true,
        isTornDown: Bool = false
    ) {
        self.targetID = targetID
        self.kind = kind
        self.url = url
        self.title = title
        self.isActive = isActive
        self.aiReadEnabled = aiReadEnabled
        self.isTornDown = isTornDown
    }
}

/// Audit record emitted whenever a citation jump dispatches a source highlight directive.
public struct SourceHighlightEvent: Sendable, Equatable {
    public let targetID: String
    public let targetKind: TargetKind
    public let url: String
    public let citationIndex: Int
    public let excerpt: String
    public let snippetAnchor: String
    public let cdpMessageID: Int32
    public let cdpDispatched: Bool
    public let cdpResponseOk: Bool
    public let timestamp: Date

    public init(
        targetID: String,
        targetKind: TargetKind,
        url: String,
        citationIndex: Int,
        excerpt: String,
        snippetAnchor: String,
        cdpMessageID: Int32,
        cdpDispatched: Bool,
        cdpResponseOk: Bool,
        timestamp: Date = Date()
    ) {
        self.targetID = targetID
        self.targetKind = targetKind
        self.url = url
        self.citationIndex = citationIndex
        self.excerpt = excerpt
        self.snippetAnchor = snippetAnchor
        self.cdpMessageID = cdpMessageID
        self.cdpDispatched = cdpDispatched
        self.cdpResponseOk = cdpResponseOk
        self.timestamp = timestamp
    }
}

/// Clean integration protocol decoupling `DualTargetCdpBridge` from concrete window controllers.
///
/// Allows `BrowserWindowController` (`TabManager` + `SidePanelController`) to plug in with
/// zero architectural coupling while keeping `@active_tab` and `@sidepanel` strictly isolated.
@MainActor
public protocol DualTargetHostProvider: AnyObject {
    /// Active main browser tab snapshot (`@active_tab`), if any.
    var activeMainTabTarget: DualTargetHostSnapshot? { get }

    /// Native 44px Side Panel snapshot (`@sidepanel`), or `nil` when closed / physically torn down.
    var sidePanelTarget: DualTargetHostSnapshot? { get }

    /// All currently open main browser tabs in this window.
    var allMainTabTargets: [DualTargetHostSnapshot] { get }

    /// Returns the live `PrismCefHostHandle` (`OpaquePointer`) for `targetID`
    /// (`@active_tab`, `@sidepanel`, or an explicit tab ID).
    func cefHostHandle(for targetID: String) -> OpaquePointer?

    /// Switches focus to `targetID` (selecting the owning main tab or revealing/expanding `@sidepanel`).
    @discardableResult
    func activateTarget(targetID: String) -> Bool

    /// Optional extracted reader text/Markdown when bridge-host-only mode lacks a live Chromium DOM.
    func readerMarkdownFallback(for targetID: String) -> String?

    /// Optional UI notification invoked after a citation highlight directive is dispatched.
    @discardableResult
    func handleHighlightApplied(targetID: String, event: SourceHighlightEvent) -> Bool

    /// Navigates the real browser target (`@active_tab`, `@sidepanel`, `@new_tab`, or `tab-<uuid>`) to `url`.
    @discardableResult
    func navigateTarget(targetID: String, url: String) -> Bool
}

public extension DualTargetHostProvider {
    var allMainTabTargets: [DualTargetHostSnapshot] {
        if let active = activeMainTabTarget {
            return [active]
        }
        return []
    }

    func readerMarkdownFallback(for targetID: String) -> String? {
        nil
    }

    @discardableResult
    func handleHighlightApplied(targetID: String, event: SourceHighlightEvent) -> Bool {
        false
    }

    @discardableResult
    func navigateTarget(targetID: String, url: String) -> Bool {
        false
    }
}

/// Lightweight closure-based adapter implementing `DualTargetHostProvider` so window controllers
/// can wire `TabManager` and `SidePanelController` in a few lines without extra boilerplate.
@MainActor
public final class ClosureDualTargetHostProvider: DualTargetHostProvider {
    private let activeMainTabProvider: @MainActor () -> DualTargetHostSnapshot?
    private let sidePanelProvider: @MainActor () -> DualTargetHostSnapshot?
    private let allMainTabsProvider: @MainActor () -> [DualTargetHostSnapshot]
    private let hostHandleResolver: @MainActor (String) -> OpaquePointer?
    private let targetActivator: @MainActor (String) -> Bool
    private let readerFallbackProvider: @MainActor (String) -> String?
    private let highlightHandler: @MainActor (String, SourceHighlightEvent) -> Bool
    private let targetNavigator: @MainActor (String, String) -> Bool

    public init(
        activeMainTab: @escaping @MainActor () -> DualTargetHostSnapshot?,
        sidePanel: @escaping @MainActor () -> DualTargetHostSnapshot?,
        allMainTabs: (@MainActor () -> [DualTargetHostSnapshot])? = nil,
        cefHostHandle: @escaping @MainActor (String) -> OpaquePointer?,
        activateTarget: @escaping @MainActor (String) -> Bool,
        readerMarkdownFallback: (@MainActor (String) -> String?)? = nil,
        onHighlightApplied: (@MainActor (String, SourceHighlightEvent) -> Bool)? = nil,
        navigateTarget: (@MainActor (String, String) -> Bool)? = nil
    ) {
        self.activeMainTabProvider = activeMainTab
        self.sidePanelProvider = sidePanel
        self.allMainTabsProvider = allMainTabs ?? {
            if let active = activeMainTab() {
                return [active]
            }
            return []
        }
        self.hostHandleResolver = cefHostHandle
        self.targetActivator = activateTarget
        self.readerFallbackProvider = readerMarkdownFallback ?? { _ in nil }
        self.highlightHandler = onHighlightApplied ?? { _, _ in false }
        self.targetNavigator = navigateTarget ?? { _, _ in false }
    }

    public var activeMainTabTarget: DualTargetHostSnapshot? {
        activeMainTabProvider()
    }

    public var sidePanelTarget: DualTargetHostSnapshot? {
        sidePanelProvider()
    }

    public var allMainTabTargets: [DualTargetHostSnapshot] {
        allMainTabsProvider()
    }

    public func cefHostHandle(for targetID: String) -> OpaquePointer? {
        hostHandleResolver(targetID)
    }

    @discardableResult
    public func activateTarget(targetID: String) -> Bool {
        targetActivator(targetID)
    }

    public func readerMarkdownFallback(for targetID: String) -> String? {
        readerFallbackProvider(targetID)
    }

    @discardableResult
    public func handleHighlightApplied(targetID: String, event: SourceHighlightEvent) -> Bool {
        highlightHandler(targetID, event)
    }

    @discardableResult
    public func navigateTarget(targetID: String, url: String) -> Bool {
        targetNavigator(targetID, url)
    }
}

// MARK: - CDP Response & Dispatch Telemetry Models

/// Mouse event types mapped directly to CDP `Input.dispatchMouseEvent`.
public enum CdpMouseEventType: String, Sendable, Equatable {
    case mouseMoved
    case mousePressed
    case mouseReleased
    case mouseWheel
}

/// Mouse buttons mapped directly to CDP `Input.dispatchMouseEvent`.
public enum CdpMouseButton: String, Sendable, Equatable {
    case none
    case left
    case middle
    case right
}

/// Normalized CDP response delivered from `CefBridge` Hook 3 (`PrismCdpResponseCallback`).
public struct CdpCommandResponse: Sendable, Equatable {
    public let targetKind: PrismCefTargetKind
    public let method: String
    public let messageID: Int32
    public let ok: Bool
    public let payloadJSON: String?
    public let errorMessage: String?

    public init(
        targetKind: PrismCefTargetKind,
        method: String,
        messageID: Int32,
        ok: Bool,
        payloadJSON: String?,
        errorMessage: String?
    ) {
        self.targetKind = targetKind
        self.method = method
        self.messageID = messageID
        self.ok = ok
        self.payloadJSON = payloadJSON
        self.errorMessage = errorMessage
    }
}

/// Audit record of a single CDP command dispatched through `DualTargetCdpBridge`.
public struct CdpDispatchRecord: Sendable, Equatable {
    public let targetID: String
    public let targetKind: PrismCefTargetKind
    public let method: String
    public let paramsJSON: String
    public let messageID: Int32
    public let response: CdpCommandResponse?
    public let timestamp: Date

    public init(
        targetID: String,
        targetKind: PrismCefTargetKind,
        method: String,
        paramsJSON: String,
        messageID: Int32,
        response: CdpCommandResponse?,
        timestamp: Date = Date()
    ) {
        self.targetID = targetID
        self.targetKind = targetKind
        self.method = method
        self.paramsJSON = paramsJSON
        self.messageID = messageID
        self.response = response
        self.timestamp = timestamp
    }
}

// MARK: - Zero-AI Domain Policy Evaluator (Synced with contracts/security/zero_ai_domains.toml)

/// Fail-closed evaluator loaded directly from `contracts/security/zero_ai_domains.toml`
/// and dynamically gated by `PrismCoreService.getSecurityPolicy()`.
///
/// Mirrors Rust `crates/prism-guard/src/zero_ai.rs` normalization semantics:
/// - Strips trailing DNS root dots (e.g. `CHASE.COM.` -> `chase.com`).
/// - Percent-decodes printable ASCII bytes (defeating `%64ashboard` / `%2Fdashboard`).
/// - Collapses consecutive `/` and resolves `.` / `..` segments (defeating `/docs/../dashboard` & `//dashboard`).
/// - Fails closed (`true`) on malformed non-empty, non-`about:blank` URLs.
public struct ZeroAiPolicyEvaluator: Sendable {
    private enum PathRule: Sendable {
        case prefix(String)
        case segment(String)
    }

    private struct PatternRule: Sendable {
        let hostBase: String
        let includeSubdomains: Bool
        let pathRule: PathRule?

        func matches(host: String, normalizedPath: String) -> Bool {
            let hostMatched: Bool
            if includeSubdomains {
                hostMatched = host == hostBase || host.hasSuffix(".\(hostBase)")
            } else {
                hostMatched = host == hostBase
            }
            guard hostMatched else { return false }

            switch pathRule {
            case nil:
                return true
            case let .prefix(prefix):
                return normalizedPath.hasPrefix(prefix)
            case let .segment(segment):
                return normalizedPath == segment || normalizedPath.hasPrefix("\(segment)/")
            }
        }
    }

    private static let embeddedFallbackPatterns: [String] = [
        "*.chase.com",
        "*.bankofamerica.com",
        "*.wellsfargo.com",
        "*.citibank.com",
        "*.hsbc.com",
        "*.cathaybk.com.tw",
        "*.esunbank.com.tw",
        "*.ctbcbank.com",
        "*.fubon.com",
        "*.paypal.com",
        "*.stripe.com/dashboard*",
        "*.1password.com",
        "*.bitwarden.com",
        "*.dashlane.com",
        "*.mychart.org",
        "*.nhi.gov.tw",
        "*.irs.gov",
        "*.etax.nat.gov.tw",
    ]

    private let rules: [PatternRule]
    private let exactHostRules: [String: [PatternRule]]
    private let suffixHostRules: [String: [PatternRule]]

    public init(zeroAiConfigPath: String) {
        let parsed = Self.loadPatterns(fromPath: zeroAiConfigPath)
        let effective = parsed.isEmpty ? Self.embeddedFallbackPatterns : parsed
        let compiled = effective.compactMap { Self.compileRule($0, rejectBroadWildcard: false) }
        self.rules = compiled

        var exactMap: [String: [PatternRule]] = [:]
        var suffixMap: [String: [PatternRule]] = [:]
        for rule in compiled {
            if rule.includeSubdomains {
                suffixMap[rule.hostBase, default: []].append(rule)
            } else {
                exactMap[rule.hostBase, default: []].append(rule)
            }
        }
        self.exactHostRules = exactMap
        self.suffixHostRules = suffixMap
    }

    /// O(labels) host-indexed Zero-AI check for already-parsed `http`/`https` URLs.
    /// Semantically identical to `isBlocked(url:policy:)` without redundant `URLComponents` parsing.
    public func isBlockedParsed(
        host rawHost: String,
        percentEncodedPath rawPath: String,
        policy: SecurityPolicyConfig
    ) -> Bool {
        guard policy.zeroAiDomainsEnabled else {
            return false
        }
        let host = Self.stripTrailingDots(rawHost.lowercased())
        guard !host.isEmpty else {
            return true
        }
        return matchesAnyRuleAndNotAllowlisted(
            normalizedHost: host,
            percentEncodedPath: rawPath,
            policy: policy
        )
    }

    public func isBlocked(url rawURL: String, policy: SecurityPolicyConfig) -> Bool {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        // Explicit safe empty start pages (aligned 1:1 with Rust `prism-guard` `SafeInternalPage`).
        if lower == "about:blank" || lower == "prism://newtab" || lower == "prism://newtab/" {
            return false
        }

        // Sensitive internal pages (`prism://settings/*`, `prism://passwords`, `prism://history`,
        // etc.) and malformed/untrusted schemes remain fail-closed even when domain blocking is off.
        guard let parsed = Self.parseAndNormalizeTargetURL(trimmed) else {
            return true
        }

        guard policy.zeroAiDomainsEnabled else {
            return false
        }

        return matchesAnyRuleAndNotAllowlisted(
            normalizedHost: parsed.host,
            preNormalizedPath: parsed.normalizedPath,
            policy: policy
        )
    }

    private func matchesAnyRuleAndNotAllowlisted(
        normalizedHost host: String,
        percentEncodedPath rawPath: String? = nil,
        preNormalizedPath: String? = nil,
        policy: SecurityPolicyConfig
    ) -> Bool {
        var matchedHostRule = false
        var cachedNormalizedPath: String? = preNormalizedPath

        func resolvedNormalizedPath() -> String {
            if let existing = cachedNormalizedPath {
                return existing
            }
            let computed = Self.normalizePath(rawPath ?? "")
            cachedNormalizedPath = computed
            return computed
        }

        func checkRuleList(_ list: [PatternRule]) -> Bool {
            for rule in list {
                if rule.pathRule == nil {
                    return true
                }
                if rule.matches(host: host, normalizedPath: resolvedNormalizedPath()) {
                    return true
                }
            }
            return false
        }

        if let exactList = exactHostRules[host], checkRuleList(exactList) {
            matchedHostRule = true
        }

        if !matchedHostRule {
            // Walk domain suffixes from full host down to registrable suffix (`a.b.c` -> `b.c` -> `c`).
            if let directSuffixList = suffixHostRules[host], checkRuleList(directSuffixList) {
                matchedHostRule = true
            } else {
                var idx = host.startIndex
                while idx < host.endIndex {
                    if host[idx] == "." {
                        let next = host.index(after: idx)
                        if next < host.endIndex {
                            let suffix = String(host[next...])
                            if let suffixList = suffixHostRules[suffix], checkRuleList(suffixList) {
                                matchedHostRule = true
                                break
                            }
                        }
                    }
                    idx = host.index(after: idx)
                }
            }
        }

        guard matchedHostRule else {
            return false
        }

        // Respect user-configured allowlist domains from native Settings -> Security & Expert Mode,
        // applying the same trailing-dot & broad-wildcard rejection as Rust `prism-guard`.
        if !policy.userAllowlistDomains.isEmpty {
            let normPath = resolvedNormalizedPath()
            for allowEntry in policy.userAllowlistDomains {
                if let allowRule = Self.compileRule(allowEntry, rejectBroadWildcard: true),
                   allowRule.matches(host: host, normalizedPath: normPath)
                {
                    return false
                }
            }
        }

        return true
    }

    private struct NormalizedTargetURL {
        let host: String
        let normalizedPath: String
    }

    private static func parseAndNormalizeTargetURL(_ trimmed: String) -> NormalizedTargetURL? {
        // Reject ASCII control characters immediately (fail-closed).
        if trimmed.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }) {
            return nil
        }

        let candidate: String
        if trimmed.contains("://") {
            candidate = trimmed
        } else if !trimmed.contains(where: { $0.isWhitespace }) {
            // Bare domain without scheme (e.g. "chase.com/login")
            let lower = trimmed.lowercased()
            if lower.contains(":") {
                // Non-http/https schemes like `javascript:`, `file:`, `data:` fail-closed.
                return nil
            }
            candidate = "https://\(trimmed)"
        } else {
            return nil
        }

        guard let schemeRange = candidate.range(of: "://") else {
            return nil
        }
        let scheme = candidate[..<schemeRange.lowerBound].lowercased()
        guard scheme == "http" || scheme == "https" else {
            return nil
        }

        let afterScheme = candidate[schemeRange.upperBound...]
        let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        let authority = String(afterScheme[..<authorityEnd])
        guard !authority.isEmpty,
              !authority.contains("\\"),
              !authority.contains(where: { $0.isWhitespace })
        else {
            return nil
        }

        guard let components = URLComponents(string: candidate),
              let rawHost = components.host,
              !rawHost.isEmpty
        else {
            return nil
        }

        let host = Self.stripTrailingDots(rawHost.lowercased())
        guard !host.isEmpty, !host.contains(where: { $0.isWhitespace }) else {
            return nil
        }

        // Extract raw percent-encoded path from `URLComponents` so we control decoding & dot-segment resolution.
        let rawPath = components.percentEncodedPath
        let normalizedPath = Self.normalizePath(rawPath)

        return NormalizedTargetURL(host: host, normalizedPath: normalizedPath)
    }

    private static func loadPatterns(fromPath path: String) -> [String] {
        guard !path.isEmpty,
              let content = try? String(contentsOfFile: path, encoding: .utf8)
        else {
            return []
        }

        var inZeroAiSection = false
        var collectingArray = false
        var patterns: [String] = []

        for rawLine in content.components(separatedBy: .newlines) {
            let withoutComment: String
            if let hashIdx = rawLine.firstIndex(of: "#") {
                withoutComment = String(rawLine[..<hashIdx])
            } else {
                withoutComment = rawLine
            }
            let line = withoutComment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            if line.hasPrefix("[") && line.hasSuffix("]") {
                inZeroAiSection = (line == "[zero_ai_domains]")
                collectingArray = false
                continue
            }

            guard inZeroAiSection else { continue }

            if line.hasPrefix("patterns") && line.contains("[") {
                collectingArray = true
            }

            if collectingArray {
                let extracted = extractQuotedStrings(from: line)
                patterns.append(contentsOf: extracted)
                if line.contains("]") {
                    collectingArray = false
                }
            }
        }

        return patterns
    }

    private static func extractQuotedStrings(from line: String) -> [String] {
        var result: [String] = []
        var insideQuotes = false
        var current = ""
        for ch in line {
            if ch == "\"" {
                if insideQuotes {
                    if !current.isEmpty {
                        result.append(current)
                    }
                    current = ""
                    insideQuotes = false
                } else {
                    insideQuotes = true
                }
            } else if insideQuotes {
                current.append(ch)
            }
        }
        return result
    }

    private static func compileRule(_ raw: String, rejectBroadWildcard: Bool) -> PatternRule? {
        var normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }

        let loweredPrefix = normalized.lowercased()
        if loweredPrefix.hasPrefix("https://") {
            normalized = String(normalized.dropFirst("https://".count))
        } else if loweredPrefix.hasPrefix("http://") {
            normalized = String(normalized.dropFirst("http://".count))
        }

        if let qIdx = normalized.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            normalized = String(normalized[..<qIdx])
        }

        let hostPart: String
        let pathPart: String?
        if let slashIdx = normalized.firstIndex(of: "/") {
            hostPart = String(normalized[..<slashIdx])
            pathPart = String(normalized[slashIdx...])
        } else {
            hostPart = normalized
            pathPart = nil
        }

        let hostNoPort = hostPart.split(separator: ":", maxSplits: 1).first.map(String.init) ?? hostPart
        let includeSubdomains: Bool
        let baseRaw: String
        if hostNoPort.hasPrefix("*.") {
            includeSubdomains = true
            baseRaw = String(hostNoPort.dropFirst(2))
        } else if hostNoPort == "*" {
            return nil
        } else {
            includeSubdomains = false
            baseRaw = hostNoPort
        }

        let hostBase = stripTrailingDots(baseRaw.lowercased())
        guard !hostBase.isEmpty, !hostBase.contains("*") else {
            return nil
        }
        if rejectBroadWildcard && !hostBase.contains(".") && hostBase != "localhost" {
            return nil
        }

        let pathRule: PathRule?
        if let p = pathPart, p != "/" && p != "/*" {
            if p.hasSuffix("*") {
                let prefixRaw = String(p.dropLast())
                let keepTrailingSlash = prefixRaw.hasSuffix("/") && prefixRaw.count > 1
                var norm = normalizePath(prefixRaw)
                if norm.isEmpty || norm == "/" {
                    pathRule = nil
                } else {
                    if keepTrailingSlash && !norm.hasSuffix("/") {
                        norm.append("/")
                    }
                    pathRule = .prefix(norm)
                }
            } else {
                var norm = normalizePath(p)
                while norm.count > 1 && norm.hasSuffix("/") {
                    norm.removeLast()
                }
                pathRule = (norm.isEmpty || norm == "/") ? nil : .segment(norm)
            }
        } else {
            pathRule = nil
        }

        return PatternRule(
            hostBase: hostBase,
            includeSubdomains: includeSubdomains,
            pathRule: pathRule
        )
    }

    private static func stripTrailingDots(_ host: String) -> String {
        var result = host
        while result.hasSuffix(".") {
            result.removeLast()
        }
        return result
    }

    /// Percent-decodes printable ASCII bytes (including `%2F` and `%64`), collapses consecutive
    /// slashes, resolves `.` and `..` segments, and lowercases ASCII characters.
    private static func normalizePath(_ rawPath: String) -> String {
        let decoded = percentDecodeAscii(rawPath)
        var segments: [String] = []
        for seg in decoded.split(separator: "/", omittingEmptySubsequences: false) {
            if seg.isEmpty || seg == "." {
                continue
            }
            if seg == ".." {
                _ = segments.popLast()
            } else {
                segments.append(seg.lowercased())
            }
        }
        return "/" + segments.joined(separator: "/")
    }

    private static func percentDecodeAscii(_ input: String) -> String {
        let bytes = Array(input.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == UInt8(ascii: "%"),
               i + 2 < bytes.count,
               let hi = hexVal(bytes[i + 1]),
               let lo = hexVal(bytes[i + 2])
            {
                let decodedByte = (hi << 4) | lo
                if (0x20...0x7E).contains(decodedByte) {
                    out.append(decodedByte)
                    i += 3
                    continue
                }
            }
            out.append(bytes[i])
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func hexVal(_ b: UInt8) -> UInt8? {
        switch b {
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            return b - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"):
            return b - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"):
            return b - UInt8(ascii: "A") + 10
        default:
            return nil
        }
    }
}

/// Optional rich DOM metadata forwarded to `RedActionSurfaceGuard` during `executeAction`.
public struct ActionSurfaceMetadata: Sendable, Equatable {
    public let elementLabel: String?
    public let inputType: String?
    public let httpMethod: String?
    public let sourcePane: TargetKind?

    public init(
        elementLabel: String? = nil,
        inputType: String? = nil,
        httpMethod: String? = nil,
        sourcePane: TargetKind? = nil
    ) {
        self.elementLabel = elementLabel
        self.inputType = inputType
        self.httpMethod = httpMethod
        self.sourcePane = sourcePane
    }
}

/// Strict fail-closed default presenter used when no interactive AppKit `NSPanel` presenter is injected.
private final class FailClosedRedActionPresenter: RedActionConfirmationPresenting, @unchecked Sendable {
    func presentConfirmation(for prompt: RedActionPrompt) -> Bool {
        false
    }
}

// MARK: - Memory-Safe C Callback Observer Registry (Zero UAF Regardless of Teardown Order)

/// Per-host observer storing synchronous and asynchronous CDP responses safely across threads.
private final class CdpObserverBox: @unchecked Sendable {
    private struct State {
        var syncCaptureActive: Bool = false
        var syncCaptureMethod: String = ""
        var capturedSyncResponse: CdpCommandResponse?
        var deliveredByMessageID: [Int32: CdpCommandResponse] = [:]
        var waitersByMessageID: [Int32: CheckedContinuation<CdpCommandResponse, Never>] = [:]
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    func beginSyncCapture(method: String) {
        state.withLock { s in
            s.syncCaptureActive = true
            s.syncCaptureMethod = method
            s.capturedSyncResponse = nil
        }
    }

    func finishSyncCapture(messageID: Int32) -> CdpCommandResponse? {
        state.withLock { s in
            s.syncCaptureActive = false
            if let captured = s.capturedSyncResponse {
                s.capturedSyncResponse = nil
                if messageID > 0 {
                    s.deliveredByMessageID.removeValue(forKey: messageID)
                }
                return captured
            }
            if messageID > 0, let delivered = s.deliveredByMessageID.removeValue(forKey: messageID) {
                return delivered
            }
            return nil
        }
    }

    func receive(response: CdpCommandResponse) {
        let waiterToResume: CheckedContinuation<CdpCommandResponse, Never>? = state.withLock { s in
            if s.syncCaptureActive && (response.method == s.syncCaptureMethod || response.messageID == -1) {
                s.capturedSyncResponse = response
                return nil
            }
            if let waiter = s.waitersByMessageID.removeValue(forKey: response.messageID) {
                return waiter
            }
            s.deliveredByMessageID[response.messageID] = response
            // Cap retained unmatched responses to prevent unbounded growth.
            if s.deliveredByMessageID.count > 64, let oldestKey = s.deliveredByMessageID.keys.min() {
                s.deliveredByMessageID.removeValue(forKey: oldestKey)
            }
            return nil
        }
        waiterToResume?.resume(returning: response)
    }

    func registerWaiter(
        messageID: Int32,
        continuation: CheckedContinuation<CdpCommandResponse, Never>
    ) {
        let immediate: CdpCommandResponse? = state.withLock { s in
            if let existing = s.deliveredByMessageID.removeValue(forKey: messageID) {
                return existing
            }
            s.waitersByMessageID[messageID] = continuation
            return nil
        }
        if let immediate {
            continuation.resume(returning: immediate)
        }
    }

    func expireWaiter(messageID: Int32, fallback: CdpCommandResponse) {
        let waiter = state.withLock { s in
            s.waitersByMessageID.removeValue(forKey: messageID)
        }
        waiter?.resume(returning: fallback)
    }

    func cancelAllWaiters() {
        let waiters: [(Int32, CheckedContinuation<CdpCommandResponse, Never>)] = state.withLock { s in
            let drained = Array(s.waitersByMessageID)
            s.waitersByMessageID.removeAll()
            return drained
        }
        for (msgID, continuation) in waiters {
            continuation.resume(
                returning: CdpCommandResponse(
                    targetKind: .mainTab,
                    method: "Cdp.Cancelled",
                    messageID: msgID,
                    ok: false,
                    payloadJSON: nil,
                    errorMessage: "CDP observer detached before response arrived"
                )
            )
        }
    }
}

/// Process-wide weak-reference registry mapping integer observer tokens to `CdpObserverBox`.
/// Passing an integer token as `void *context` guarantees zero Use-After-Free regardless of
/// whether the C `PrismCefHostHandle` or `DualTargetCdpBridge` is destroyed first.
private final class CdpObserverRegistry: @unchecked Sendable {
    static let shared = CdpObserverRegistry()

    private struct WeakBox {
        weak var box: CdpObserverBox?
    }

    private struct State {
        var nextToken: UInt = 1
        var boxes: [UInt: WeakBox] = [:]
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    func register(_ box: CdpObserverBox) -> UInt {
        state.withLock { s in
            let token = s.nextToken
            s.nextToken &+= 1
            if s.nextToken == 0 {
                s.nextToken = 1
            }
            s.boxes[token] = WeakBox(box: box)
            return token
        }
    }

    func unregister(token: UInt) {
        state.withLock { s in
            _ = s.boxes.removeValue(forKey: token)
        }
    }

    func box(for token: UInt) -> CdpObserverBox? {
        state.withLock { s in
            s.boxes[token]?.box
        }
    }
}

private let prismDualTargetCdpResponseCallback: PrismCdpResponseCallback = {
    targetKind, methodPtr, rawResponse, rawContext in
    guard let rawContext else { return }
    let token = UInt(bitPattern: rawContext)
    guard let observer = CdpObserverRegistry.shared.box(for: token) else {
        return
    }
    let method = String(cString: methodPtr)
    let payload = rawResponse.payload_json.map { String(cString: $0) }
    let error = rawResponse.error_message.map { String(cString: $0) }
    let response = CdpCommandResponse(
        targetKind: targetKind,
        method: method,
        messageID: rawResponse.message_id,
        ok: rawResponse.ok,
        payloadJSON: payload,
        errorMessage: error
    )
    observer.receive(response: response)
}

// MARK: - Local Main-Tab Revision, Element Index & Delta Diffing State (Mirrors Rust `PrismEngine` Semantics)

/// Structured reference captured when `readPage` / `readPageAsync` assigns sequential `[nodeId]`
/// indices to live Chromium AXTree or DOM outline elements, enabling subsequent `click`, `type`,
/// `select`, and `pressKey` actions to target exact live DOM nodes.
public struct IndexedAxElementRef: Sendable, Equatable {
    public let nodeID: UInt32
    public let backendDOMNodeId: Int?
    public let domMapIndex: Int?
    public let role: String
    public let name: String
    public let value: String?

    public init(
        nodeID: UInt32,
        backendDOMNodeId: Int? = nil,
        domMapIndex: Int? = nil,
        role: String,
        name: String,
        value: String? = nil
    ) {
        self.nodeID = nodeID
        self.backendDOMNodeId = backendDOMNodeId
        self.domMapIndex = domMapIndex
        self.role = role
        self.name = name
        self.value = value
    }
}

/// Normalized keyboard event specification for CDP `Input.dispatchKeyEvent`.
public struct CdpKeyEventDescriptor: Sendable, Equatable {
    public let key: String
    public let code: String
    public let text: String?
    public let windowsVirtualKeyCode: Int
    /// CDP modifier bitmask: Alt=1, Ctrl=2, Meta=4, Shift=8.
    public let modifiers: Int

    public init(
        key: String,
        code: String,
        text: String?,
        windowsVirtualKeyCode: Int,
        modifiers: Int = 0
    ) {
        self.key = key
        self.code = code
        self.text = text
        self.windowsVirtualKeyCode = windowsVirtualKeyCode
        self.modifiers = modifiers
    }
}

private struct MainTabRevisionState {
    var currentRev: UInt64 = 1
    var url: String = ""
    var snapshotsByRev: [UInt64: [String]] = [:]
    var indexedElements: [UInt32: IndexedAxElementRef] = [:]
    var lastRenderedContent: String = ""
}

// MARK: - DualTargetCdpBridge

/// Dual-target CDP coordinator unifying isolated `CefBridge` Hook 3 dispatch (`MainTab` & `SidePanel`)
/// with the real Rust `PrismCoreService` (`listTargets`, `readPage`, `executeAction`, `runDsl`),
/// preserving strict `axtree_rev` locking, Delta Diffing, Zero-AI blocking, and SidePanel AI Read gates.
@MainActor
public final class DualTargetCdpBridge {
    public let coreService: PrismCoreService
    public weak var hostProvider: DualTargetHostProvider?

    private let zeroAiEvaluator: ZeroAiPolicyEvaluator
    private var surfaceGuard: RedActionSurfaceGuard

    private struct AttachedHostEntry {
        let token: UInt
        let observer: CdpObserverBox
    }

    private var attachedHostsByPointer: [UInt: AttachedHostEntry] = [:]
    private var mainTabRevisions: [String: MainTabRevisionState] = [:]
    private var backgroundFocusEmulationDepth: [String: Int] = [:]
    private var sidePanelLastURL: String = ""
    private var sidePanelCdpSnapshotsByRev: [UInt64: [String]] = [:]
    private var sidePanelIndexedElements: [UInt32: IndexedAxElementRef] = [:]

    /// Ordered telemetry log of every CDP command dispatched via Hook 3.
    public private(set) var dispatchHistory: [CdpDispatchRecord] = []

    /// Ordered audit trail of source excerpt highlight directives dispatched from `[來源 N]` clicks.
    public private(set) var highlightEvents: [SourceHighlightEvent] = []

    /// Optional hook fired whenever a source highlight directive is dispatched.
    public var onHighlightEvent: ((SourceHighlightEvent) -> Void)?

    public init(
        coreService: PrismCoreService,
        hostProvider: DualTargetHostProvider? = nil,
        redActionPresenter: (any RedActionConfirmationPresenting)? = nil
    ) {
        self.coreService = coreService
        self.hostProvider = hostProvider
        self.zeroAiEvaluator = ZeroAiPolicyEvaluator(zeroAiConfigPath: coreService.zeroAiConfigPath)
        self.surfaceGuard = RedActionSurfaceGuard(
            coreService: coreService,
            presenter: redActionPresenter ?? FailClosedRedActionPresenter()
        )
    }

    /// Replaces the Red-tier confirmation presenter used for defense-in-depth surface checks.
    /// Passing `nil` restores strict fail-closed (`false`) behavior.
    public func setRedActionPresenter(_ presenter: (any RedActionConfirmationPresenting)?) {
        self.surfaceGuard = RedActionSurfaceGuard(
            coreService: coreService,
            presenter: presenter ?? FailClosedRedActionPresenter()
        )
    }

    deinit {
        for entry in attachedHostsByPointer.values {
            CdpObserverRegistry.shared.unregister(token: entry.token)
            entry.observer.cancelAllWaiters()
        }
    }

    /// Cleanly detaches a `PrismCefHostHandle` prior to its teardown.
    public func detachHost(_ handle: OpaquePointer) {
        let key = UInt(bitPattern: handle)
        if !prism_cef_host_is_torn_down(handle) {
            prism_cef_host_register_cdp_response_callback(handle, nil, nil)
        }
        if let entry = attachedHostsByPointer.removeValue(forKey: key) {
            CdpObserverRegistry.shared.unregister(token: entry.token)
            entry.observer.cancelAllWaiters()
        }
    }

    /// Returns whether `url` is currently blocked by Zero-AI policy (live against `coreService`).
    public func isZeroAiBlocked(url: String) -> Bool {
        zeroAiEvaluator.isBlocked(url: url, policy: coreService.getSecurityPolicy())
    }

    /// Optional unified observer notified whenever ANY AI caller reads, acts on, or runs DSL
    /// against a live browser tab so the window can automatically group and highlight AI-controlled
    /// tabs without switching the user's active tab or stealing focus.
    public var onAiTargetActivity: (@MainActor (_ targetID: String, _ source: String) -> Void)?

    /// Emits an AI tab-control activity notification resolving `@active_tab` to its concrete tab ID.
    public func notifyAiTargetActivity(targetID: String, source: String = "AI") {
        let resolvedID: String
        if targetID == DualTargetConstants.activeTabTargetID,
           let active = hostProvider?.activeMainTabTarget
        {
            resolvedID = active.targetID
        } else {
            resolvedID = targetID
        }
        guard resolvedID != DualTargetConstants.sidePanelTargetID else { return }
        onAiTargetActivity?(resolvedID, source)
    }

    /// Resolves and activates the target tab or side panel via `hostProvider`.
    @discardableResult
    public func activateTarget(targetID: String) -> Bool {
        hostProvider?.activateTarget(targetID: targetID) ?? false
    }

    // MARK: - Target Resolution & `PrismCoreService.listTargets()`

    /// Lists all active targets combining real Rust `PrismCoreService.listTargets()` with live
    /// macOS window hosts (`TabManager` main tabs + `@sidepanel`), preserving Zero-AI and
    /// `aiReadEnabled` flags.
    public func listTargets() throws -> [BrowserTarget] {
        let rustTargets = try coreService.listTargets()
        var mergedByID: [String: BrowserTarget] = [:]
        var orderedIDs: [String] = []

        for target in rustTargets {
            mergedByID[target.targetId] = target
            orderedIDs.append(target.targetId)
        }

        let policy = coreService.getSecurityPolicy()

        if let provider = hostProvider {
            for tab in provider.allMainTabTargets where !tab.isTornDown {
                if mergedByID[tab.targetID] == nil {
                    let target = BrowserTarget(
                        targetId: tab.targetID,
                        kind: .mainTab,
                        url: tab.url,
                        title: tab.title,
                        isActive: tab.isActive,
                        isZeroAiBlocked: zeroAiEvaluator.isBlocked(url: tab.url, policy: policy),
                        aiReadEnabled: tab.aiReadEnabled
                    )
                    mergedByID[tab.targetID] = target
                    orderedIDs.append(tab.targetID)
                }
            }

            if let sidePanel = provider.sidePanelTarget, !sidePanel.isTornDown {
                if mergedByID[DualTargetConstants.sidePanelTargetID] == nil {
                    let target = BrowserTarget(
                        targetId: DualTargetConstants.sidePanelTargetID,
                        kind: .sidePanel,
                        url: sidePanel.url,
                        title: sidePanel.title,
                        isActive: sidePanel.isActive,
                        isZeroAiBlocked: zeroAiEvaluator.isBlocked(url: sidePanel.url, policy: policy),
                        aiReadEnabled: sidePanel.aiReadEnabled
                    )
                    mergedByID[DualTargetConstants.sidePanelTargetID] = target
                    orderedIDs.append(DualTargetConstants.sidePanelTargetID)
                }
            }
        }

        return orderedIDs.compactMap { mergedByID[$0] }
    }

    /// Resolves a logical target snapshot (`@active_tab`, `@sidepanel`, or explicit `tab-*` ID).
    public func resolveTargetSnapshot(for targetID: String) -> DualTargetHostSnapshot? {
        if targetID == DualTargetConstants.sidePanelTargetID {
            if let sidePanel = hostProvider?.sidePanelTarget, !sidePanel.isTornDown {
                return sidePanel
            }
            if let rustSide = try? coreService.listTargets().first(where: { $0.kind == .sidePanel }) {
                return DualTargetHostSnapshot(
                    targetID: DualTargetConstants.sidePanelTargetID,
                    kind: .sidePanel,
                    url: rustSide.url,
                    title: rustSide.title,
                    isActive: rustSide.isActive,
                    aiReadEnabled: rustSide.aiReadEnabled,
                    isTornDown: false
                )
            }
            return nil
        }

        if targetID == DualTargetConstants.activeTabTargetID {
            if let active = hostProvider?.activeMainTabTarget, !active.isTornDown {
                return active
            }
            if let rustActive = try? coreService.listTargets().first(where: { $0.kind == .mainTab && $0.isActive }) {
                return DualTargetHostSnapshot(
                    targetID: rustActive.targetId,
                    kind: .mainTab,
                    url: rustActive.url,
                    title: rustActive.title,
                    isActive: true,
                    aiReadEnabled: rustActive.aiReadEnabled,
                    isTornDown: false
                )
            }
            return nil
        }

        if let provider = hostProvider {
            if let matched = provider.allMainTabTargets.first(where: { $0.targetID == targetID && !$0.isTornDown }) {
                return matched
            }
        }

        if let rustMatch = try? coreService.listTargets().first(where: { $0.targetId == targetID }) {
            return DualTargetHostSnapshot(
                targetID: rustMatch.targetId,
                kind: rustMatch.kind,
                url: rustMatch.url,
                title: rustMatch.title,
                isActive: rustMatch.isActive,
                aiReadEnabled: rustMatch.aiReadEnabled,
                isTornDown: false
            )
        }

        return nil
    }

    /// Returns the latest known `axtree_rev` for `targetID` (used for strict revision locking).
    public func latestAxTreeRev(for targetID: String) -> UInt64? {
        let canonical = canonicalMainTabKey(for: targetID)
        return mainTabRevisions[canonical]?.currentRev
    }

    /// Returns the latest indexed DOM/AX element map recorded during `readPage` / `readPageAsync`.
    public func indexedElements(for targetID: String) -> [UInt32: IndexedAxElementRef] {
        let snapshot = resolveTargetSnapshot(for: targetID)
        if targetID == DualTargetConstants.sidePanelTargetID || snapshot?.kind == .sidePanel {
            return sidePanelIndexedElements
        }
        let canonical = canonicalMainTabKey(for: snapshot?.targetID ?? targetID)
        return mainTabRevisions[canonical]?.indexedElements ?? [:]
    }

    // MARK: - Hook 3: Dual-Target CDP Commands

    /// Synchronously dispatches a CDP method through `CefBridge` Hook 3 (`prism_cef_host_dispatch_cdp`),
    /// enforcing strict `MainTab` vs `SidePanel` isolation and security checks.
    @discardableResult
    public func dispatchCdpSync(
        targetID: String,
        method: String,
        paramsJSON: String = "{}",
        enforceAiPolicy: Bool = true
    ) throws -> CdpDispatchRecord {
        let (handle, expectedKind, snapshot) = try resolveLiveCefHost(
            for: targetID,
            enforceAiPolicy: enforceAiPolicy
        )
        return try dispatchCdpOnHandleSync(
            handle: handle,
            logicalTargetID: snapshot?.targetID ?? targetID,
            targetKind: expectedKind,
            method: method,
            paramsJSON: paramsJSON
        )
    }

    /// Async CDP dispatch that returns immediately for synchronous transports/bridge-host responses
    /// and awaits asynchronous live CEF responses up to `timeoutSeconds`.
    public func dispatchCdp(
        targetID: String,
        method: String,
        paramsJSON: String = "{}",
        timeoutSeconds: TimeInterval = 2.0,
        enforceAiPolicy: Bool = true
    ) async throws -> CdpDispatchRecord {
        let (handle, expectedKind, snapshot) = try resolveLiveCefHost(
            for: targetID,
            enforceAiPolicy: enforceAiPolicy
        )
        let entry = ensureObserverAttached(to: handle)
        entry.observer.beginSyncCapture(method: method)

        let messageID: Int32 = method.withCString { methodPtr in
            paramsJSON.withCString { paramsPtr in
                prism_cef_host_dispatch_cdp(handle, expectedKind, methodPtr, paramsPtr)
            }
        }

        if let syncResponse = entry.observer.finishSyncCapture(messageID: messageID) {
            let record = CdpDispatchRecord(
                targetID: snapshot?.targetID ?? targetID,
                targetKind: expectedKind,
                method: method,
                paramsJSON: paramsJSON,
                messageID: messageID,
                response: syncResponse
            )
            appendDispatchRecord(record)
            return record
        }

        if messageID < 0 {
            let errorResp = CdpCommandResponse(
                targetKind: expectedKind,
                method: method,
                messageID: messageID,
                ok: false,
                payloadJSON: nil,
                errorMessage: "CefBridge rejected CDP dispatch for \(method)"
            )
            let record = CdpDispatchRecord(
                targetID: snapshot?.targetID ?? targetID,
                targetKind: expectedKind,
                method: method,
                paramsJSON: paramsJSON,
                messageID: messageID,
                response: errorResp
            )
            appendDispatchRecord(record)
            return record
        }

        let observer = entry.observer
        let timeoutNanos = UInt64(max(timeoutSeconds, 0.05) * 1_000_000_000.0)
        let asyncResponse = await withCheckedContinuation { (continuation: CheckedContinuation<CdpCommandResponse, Never>) in
            observer.registerWaiter(messageID: messageID, continuation: continuation)
            Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: timeoutNanos)
                observer.expireWaiter(
                    messageID: messageID,
                    fallback: CdpCommandResponse(
                        targetKind: expectedKind,
                        method: method,
                        messageID: messageID,
                        ok: false,
                        payloadJSON: nil,
                        errorMessage: "CDP response timed out after \(timeoutSeconds)s for \(method)"
                    )
                )
            }
        }

        let record = CdpDispatchRecord(
            targetID: snapshot?.targetID ?? targetID,
            targetKind: expectedKind,
            method: method,
            paramsJSON: paramsJSON,
            messageID: messageID,
            response: asyncResponse
        )
        appendDispatchRecord(record)
        return record
    }

    /// Dispatches `Accessibility.getFullAXTree` to the isolated target (`@active_tab` or `@sidepanel`).
    @discardableResult
    public func getFullAXTree(targetID: String, depth: Int? = nil) throws -> CdpDispatchRecord {
        let params: [String: Any] = depth.map { ["depth": $0] } ?? [:]
        return try dispatchCdpSync(
            targetID: targetID,
            method: "Accessibility.getFullAXTree",
            paramsJSON: Self.encodeJSON(params)
        )
    }

    /// Dispatches `DOMSnapshot.captureSnapshot` to the isolated target (`@active_tab` or `@sidepanel`).
    @discardableResult
    public func captureDOMSnapshot(
        targetID: String,
        computedStyles: [String] = []
    ) throws -> CdpDispatchRecord {
        let params: [String: Any] = ["computedStyles": computedStyles]
        return try dispatchCdpSync(
            targetID: targetID,
            method: "DOMSnapshot.captureSnapshot",
            paramsJSON: Self.encodeJSON(params)
        )
    }

    /// Dispatches `Input.dispatchMouseEvent` to the isolated target (`@active_tab` or `@sidepanel`).
    @discardableResult
    public func dispatchMouseEvent(
        targetID: String,
        type: CdpMouseEventType,
        x: Double,
        y: Double,
        button: CdpMouseButton = .left,
        clickCount: Int = 1,
        deltaX: Double = 0,
        deltaY: Double = 0
    ) throws -> CdpDispatchRecord {
        var params: [String: Any] = [
            "type": type.rawValue,
            "x": x,
            "y": y,
            "button": button.rawValue,
            "clickCount": clickCount,
        ]
        if type == .mouseWheel {
            params["deltaX"] = deltaX
            params["deltaY"] = deltaY
        }
        return try dispatchCdpSync(
            targetID: targetID,
            method: "Input.dispatchMouseEvent",
            paramsJSON: Self.encodeJSON(params)
        )
    }

    /// Dispatches `Input.insertText` to the isolated target (`@active_tab` or `@sidepanel`).
    @discardableResult
    public func insertText(targetID: String, text: String) throws -> CdpDispatchRecord {
        return try dispatchCdpSync(
            targetID: targetID,
            method: "Input.insertText",
            paramsJSON: Self.encodeJSON(["text": text])
        )
    }

    /// Dispatches a real keyboard sequence (`rawKeyDown` -> optional `char` -> `keyUp`) via CDP
    /// `Input.dispatchKeyEvent`, supporting special keys (`Enter`, `Tab`, `Escape`, arrows, etc.)
    /// and modifier combinations (`Cmd+a`, `Control+Enter`, `Shift+Tab`).
    @discardableResult
    public func dispatchKeyEvent(targetID: String, keySpec: String) throws -> [CdpDispatchRecord] {
        let descriptor = Self.parseKeyEventDescriptor(keySpec)
        var records: [CdpDispatchRecord] = []

        var downParams: [String: Any] = [
            "type": "rawKeyDown",
            "key": descriptor.key,
            "code": descriptor.code,
            "windowsVirtualKeyCode": descriptor.windowsVirtualKeyCode,
            "nativeVirtualKeyCode": descriptor.windowsVirtualKeyCode,
            "modifiers": descriptor.modifiers,
        ]
        if let text = descriptor.text, !text.isEmpty, (descriptor.modifiers & (1 | 2 | 4)) == 0 {
            downParams["text"] = text
            downParams["unmodifiedText"] = text
        }
        records.append(
            try dispatchCdpSync(
                targetID: targetID,
                method: "Input.dispatchKeyEvent",
                paramsJSON: Self.encodeJSON(downParams)
            )
        )

        if let text = descriptor.text, !text.isEmpty, (descriptor.modifiers & (1 | 2 | 4)) == 0 {
            let charParams: [String: Any] = [
                "type": "char",
                "key": descriptor.key,
                "code": descriptor.code,
                "text": text,
                "unmodifiedText": text,
                "windowsVirtualKeyCode": descriptor.windowsVirtualKeyCode,
                "nativeVirtualKeyCode": descriptor.windowsVirtualKeyCode,
                "modifiers": descriptor.modifiers,
            ]
            records.append(
                try dispatchCdpSync(
                    targetID: targetID,
                    method: "Input.dispatchKeyEvent",
                    paramsJSON: Self.encodeJSON(charParams)
                )
            )
        }

        let upParams: [String: Any] = [
            "type": "keyUp",
            "key": descriptor.key,
            "code": descriptor.code,
            "windowsVirtualKeyCode": descriptor.windowsVirtualKeyCode,
            "nativeVirtualKeyCode": descriptor.windowsVirtualKeyCode,
            "modifiers": descriptor.modifiers,
        ]
        records.append(
            try dispatchCdpSync(
                targetID: targetID,
                method: "Input.dispatchKeyEvent",
                paramsJSON: Self.encodeJSON(upParams)
            )
        )
        return records
    }

    /// Parses human-friendly key strings (e.g. `"Enter"`, `"Shift+Tab"`, `"Control+a"`, `"ArrowDown"`)
    /// into a deterministic CDP `Input.dispatchKeyEvent` descriptor.
    public static func parseKeyEventDescriptor(_ rawSpec: String) -> CdpKeyEventDescriptor {
        let trimmed = rawSpec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return CdpKeyEventDescriptor(key: "Enter", code: "Enter", text: "\r", windowsVirtualKeyCode: 13, modifiers: 0)
        }

        var modifiers = 0
        let parts: [String]
        if trimmed == "+" {
            parts = ["+"]
        } else {
            parts = trimmed.split(separator: "+", omittingEmptySubsequences: false).map { String($0) }
        }

        var keyToken = parts.last ?? trimmed
        if parts.count > 1 {
            for mod in parts.dropLast() {
                switch mod.trimmingCharacters(in: .whitespaces).lowercased() {
                case "alt", "option", "opt":
                    modifiers |= 1
                case "ctrl", "control":
                    modifiers |= 2
                case "meta", "cmd", "command", "super":
                    modifiers |= 4
                case "shift":
                    modifiers |= 8
                default:
                    break
                }
            }
            if keyToken.isEmpty {
                keyToken = "+"
            }
        }

        let lowered = keyToken.lowercased()
        switch lowered {
        case "enter", "return":
            return CdpKeyEventDescriptor(key: "Enter", code: "Enter", text: "\r", windowsVirtualKeyCode: 13, modifiers: modifiers)
        case "tab":
            return CdpKeyEventDescriptor(key: "Tab", code: "Tab", text: nil, windowsVirtualKeyCode: 9, modifiers: modifiers)
        case "escape", "esc":
            return CdpKeyEventDescriptor(key: "Escape", code: "Escape", text: nil, windowsVirtualKeyCode: 27, modifiers: modifiers)
        case "backspace":
            return CdpKeyEventDescriptor(key: "Backspace", code: "Backspace", text: nil, windowsVirtualKeyCode: 8, modifiers: modifiers)
        case "delete", "del":
            return CdpKeyEventDescriptor(key: "Delete", code: "Delete", text: nil, windowsVirtualKeyCode: 46, modifiers: modifiers)
        case "space", "spacebar", " ":
            return CdpKeyEventDescriptor(key: " ", code: "Space", text: " ", windowsVirtualKeyCode: 32, modifiers: modifiers)
        case "arrowup", "up":
            return CdpKeyEventDescriptor(key: "ArrowUp", code: "ArrowUp", text: nil, windowsVirtualKeyCode: 38, modifiers: modifiers)
        case "arrowdown", "down":
            return CdpKeyEventDescriptor(key: "ArrowDown", code: "ArrowDown", text: nil, windowsVirtualKeyCode: 40, modifiers: modifiers)
        case "arrowleft", "left":
            return CdpKeyEventDescriptor(key: "ArrowLeft", code: "ArrowLeft", text: nil, windowsVirtualKeyCode: 37, modifiers: modifiers)
        case "arrowright", "right":
            return CdpKeyEventDescriptor(key: "ArrowRight", code: "ArrowRight", text: nil, windowsVirtualKeyCode: 39, modifiers: modifiers)
        case "home":
            return CdpKeyEventDescriptor(key: "Home", code: "Home", text: nil, windowsVirtualKeyCode: 36, modifiers: modifiers)
        case "end":
            return CdpKeyEventDescriptor(key: "End", code: "End", text: nil, windowsVirtualKeyCode: 35, modifiers: modifiers)
        case "pageup":
            return CdpKeyEventDescriptor(key: "PageUp", code: "PageUp", text: nil, windowsVirtualKeyCode: 33, modifiers: modifiers)
        case "pagedown":
            return CdpKeyEventDescriptor(key: "PageDown", code: "PageDown", text: nil, windowsVirtualKeyCode: 34, modifiers: modifiers)
        default:
            if lowered.hasPrefix("f"), let fn = Int(lowered.dropFirst()), (1...12).contains(fn) {
                let label = "F\(fn)"
                return CdpKeyEventDescriptor(key: label, code: label, text: nil, windowsVirtualKeyCode: 111 + fn, modifiers: modifiers)
            }
            if keyToken.count == 1, let scalar = keyToken.unicodeScalars.first {
                let ch = keyToken
                let upper = ch.uppercased()
                let code: String
                let vk: Int
                if let ascii = upper.unicodeScalars.first?.value, ascii >= 65 && ascii <= 90 {
                    code = "Key\(upper)"
                    vk = Int(ascii)
                } else if let ascii = scalar.value as UInt32?, ascii >= 48 && ascii <= 57 {
                    code = "Digit\(ch)"
                    vk = Int(ascii)
                } else {
                    code = ch
                    vk = Int(scalar.value)
                }
                return CdpKeyEventDescriptor(key: ch, code: code, text: ch, windowsVirtualKeyCode: vk, modifiers: modifiers)
            }
            return CdpKeyEventDescriptor(key: keyToken, code: keyToken, text: nil, windowsVirtualKeyCode: 0, modifiers: modifiers)
        }
    }

    /// Dispatches a source highlight & scroll-into-view directive for a clicked `[來源 N]` citation.
    ///
    /// Enforces real-time Zero-AI and SidePanel `Allow AI Read` checks BEFORE touching CDP:
    /// if the target navigated to a Zero-AI domain or disabled `Allow AI Read` since the report
    /// was generated, CDP `Runtime.evaluate` is skipped completely (`cdpDispatched == false`).
    @discardableResult
    public func highlightSourceExcerpt(
        targetID: String,
        excerpt: String,
        citationIndex: Int,
        snippetAnchor: String
    ) -> SourceHighlightEvent {
        let snapshot = resolveTargetSnapshot(for: targetID)
        let resolvedKind = snapshot?.kind ?? (targetID == DualTargetConstants.sidePanelTargetID ? .sidePanel : .mainTab)
        let resolvedTargetID = snapshot?.targetID ?? targetID
        let resolvedURL = snapshot?.url ?? ""

        var messageID: Int32 = -1
        var dispatched = false
        var responseOk = false

        let handle = hostProvider?.cefHostHandle(for: targetID)
        let liveHostURL = handle.flatMap(Self.readLiveHostURL) ?? ""
        let effectiveURL = !liveHostURL.isEmpty ? liveHostURL : resolvedURL

        // Live security gate: never inject `Runtime.evaluate` into a Zero-AI page or
        // a SidePanel whose `Allow AI Read` permission has been turned off.
        let blockedByZeroAi = isZeroAiBlocked(url: resolvedURL)
            || (!liveHostURL.isEmpty && isZeroAiBlocked(url: liveHostURL))
        var blockedBySidePanelPolicy = false
        if resolvedKind == .sidePanel {
            if snapshot?.aiReadEnabled == false {
                blockedBySidePanelPolicy = true
            } else if let rustSide = try? coreService.listTargets().first(where: { $0.kind == .sidePanel }),
                      (!rustSide.aiReadEnabled || rustSide.isZeroAiBlocked)
            {
                blockedBySidePanelPolicy = true
            }
        }

        if !blockedByZeroAi,
           !blockedBySidePanelPolicy,
           let handle,
           !prism_cef_host_is_torn_down(handle)
        {
            let safePayloadJSON = Self.encodeJSON([
                "citationIndex": citationIndex,
                "excerpt": excerpt,
                "snippetAnchor": snippetAnchor,
            ])
            let expression = """
            (function(payload){
              var q = (payload.excerpt || "").trim();
              if (!q || typeof document === "undefined" || !document.body) { return { highlighted: false }; }
              if (typeof window.find === "function") { window.find(q.slice(0, 80), false, false, true); }
              return { highlighted: true, citationIndex: payload.citationIndex, anchor: payload.snippetAnchor };
            })(\(safePayloadJSON));
            """
            let paramsJSON = Self.encodeJSON([
                "expression": expression,
                "returnByValue": true,
            ])

            let cefKind: PrismCefTargetKind = (resolvedKind == .sidePanel) ? .sidePanel : .mainTab
            if let record = try? dispatchCdpOnHandleSync(
                handle: handle,
                logicalTargetID: resolvedTargetID,
                targetKind: cefKind,
                method: "Runtime.evaluate",
                paramsJSON: paramsJSON
            ) {
                messageID = record.messageID
                dispatched = record.messageID > 0
                responseOk = record.response?.ok ?? false
            }
        }

        let event = SourceHighlightEvent(
            targetID: resolvedTargetID,
            targetKind: resolvedKind,
            url: effectiveURL,
            citationIndex: citationIndex,
            excerpt: excerpt,
            snippetAnchor: snippetAnchor,
            cdpMessageID: messageID,
            cdpDispatched: dispatched,
            cdpResponseOk: responseOk
        )
        highlightEvents.append(event)
        if dispatched {
            _ = hostProvider?.handleHighlightApplied(targetID: resolvedTargetID, event: event)
        }
        onHighlightEvent?(event)
        return event
    }

    // MARK: - Real `PrismCoreService` Reading, Guarded Execution & DSL

    /// Reads a page in `.reader` or `.axTree` mode with strict Zero-AI enforcement, SidePanel
    /// `Allow AI Read` gating, monotonic `axtree_rev` tracking, and Delta Diffing.
    public func readPage(
        targetID: String,
        mode: ReadMode,
        deltaSinceRev: UInt64? = nil,
        maxTokens: UInt32 = 2048
    ) throws -> ReadPageResponse {
        let snapshot = resolveTargetSnapshot(for: targetID)
        notifyAiTargetActivity(targetID: snapshot?.targetID ?? targetID, source: "AI")

        // SidePanel ALWAYS routes directly through Rust `PrismCoreService.readPage` first so
        // `ZeroAiDomain`, `SidePanelAiDisabled`, and cross-pane taint recording are enforced by Rust.
        if targetID == DualTargetConstants.sidePanelTargetID || snapshot?.kind == .sidePanel {
            if let snapshot, !snapshot.aiReadEnabled {
                throw PrismError.SidePanelAiDisabled(
                    message: "SidePanel AI Read is disabled in macOS SidePanelController"
                )
            }
            if let snapshot, isZeroAiBlocked(url: snapshot.url) {
                throw PrismError.ZeroAiDomain(
                    message: "SidePanel URL \(snapshot.url) is blocked by Zero-AI policy"
                )
            }

            let rustResponse = try coreService.readPage(
                ReadPageRequest(
                    targetId: DualTargetConstants.sidePanelTargetID,
                    mode: mode,
                    deltaSinceRev: deltaSinceRev,
                    maxTokens: maxTokens
                )
            )

            // Also dispatch corresponding Hook 3 CDP capture when a live SidePanel host is attached.
            let cdpContent = captureOptionalCdpContent(
                targetID: DualTargetConstants.sidePanelTargetID,
                mode: mode
            )
            let baseContent = selectBestContent(
                cdpPayload: cdpContent,
                fallbackMarkdown: hostProvider?.readerMarkdownFallback(for: DualTargetConstants.sidePanelTargetID),
                rustContent: rustResponse.content,
                mode: mode
            )

            var finalContent = baseContent
            var finalIsDelta = rustResponse.isDelta

            if mode == .axTree, let cdpContent, !cdpContent.isEmpty {
                let currentURL = snapshot?.url ?? ""
                if !currentURL.isEmpty && currentURL != sidePanelLastURL {
                    sidePanelLastURL = currentURL
                    sidePanelCdpSnapshotsByRev.removeAll()
                }
                let currentLines = Self.normalizedSnapshotLines(from: cdpContent)
                if !rustResponse.isDelta,
                   let baseRev = deltaSinceRev,
                   let previousLines = sidePanelCdpSnapshotsByRev[baseRev]
                {
                    finalContent = Self.computeDeltaContent(
                        previousLines: previousLines,
                        currentLines: currentLines,
                        baseRev: baseRev,
                        nextRev: rustResponse.axtreeRev
                    )
                    finalIsDelta = true
                }
                sidePanelCdpSnapshotsByRev[rustResponse.axtreeRev] = currentLines
                if sidePanelCdpSnapshotsByRev.count > 32,
                   let oldest = sidePanelCdpSnapshotsByRev.keys.min()
                {
                    sidePanelCdpSnapshotsByRev.removeValue(forKey: oldest)
                }
            }

            let boundedContent = Self.truncateContent(finalContent, maxTokens: maxTokens)
            return ReadPageResponse(
                targetId: rustResponse.targetId,
                axtreeRev: rustResponse.axtreeRev,
                content: boundedContent,
                estimatedTokens: Self.estimateTokens(for: boundedContent, fallback: rustResponse.estimatedTokens),
                isDelta: finalIsDelta
            )
        }

        // MainTab path: enforce Zero-AI policy BEFORE touching Rust or CDP (0 bytes leaked).
        if let snapshot, isZeroAiBlocked(url: snapshot.url) {
            throw PrismError.ZeroAiDomain(
                message: "MainTab URL \(snapshot.url) is blocked by Zero-AI policy"
            )
        }

        // Prefer real Rust `PrismCoreService.readPage` whenever the main tab is registered in core.
        do {
            let rustResponse = try coreService.readPage(
                ReadPageRequest(
                    targetId: targetID,
                    mode: mode,
                    deltaSinceRev: deltaSinceRev,
                    maxTokens: maxTokens
                )
            )
            recordObservedRevision(for: targetID, rev: rustResponse.axtreeRev, url: snapshot?.url ?? "")
            return rustResponse
        } catch let error as PrismError {
            guard case .TargetNotFound = error else {
                throw error
            }
        }

        // UniFFI v1.0 fallback when main tab exists in Swift `TabManager` / `CefBridge` but has not
        // yet been registered in Rust `BrowserState`: capture via Hook 3 CDP + local monotonic rev
        // lock and Delta Diffing.
        guard let snapshot else {
            throw PrismError.TargetNotFound(message: "Target \(targetID) not found")
        }
        if isZeroAiBlocked(url: snapshot.url) {
            throw PrismError.ZeroAiDomain(
                message: "MainTab URL \(snapshot.url) is blocked by Zero-AI policy"
            )
        }

        let cdpPayload = captureOptionalCdpContent(targetID: snapshot.targetID, mode: mode)
        let rawContent: String
        if let cdpPayload, !cdpPayload.isEmpty {
            rawContent = cdpPayload
        } else if let fallback = hostProvider?.readerMarkdownFallback(for: snapshot.targetID), !fallback.isEmpty {
            rawContent = fallback
        } else if let fallback = hostProvider?.readerMarkdownFallback(for: targetID), !fallback.isEmpty {
            rawContent = fallback
        } else if mode == .reader {
            rawContent = "# \(snapshot.title)\n\nURL: \(snapshot.url)"
        } else {
            rawContent = "[1] document \"\(snapshot.title)\" (\(snapshot.url))"
        }

        return buildMainTabReadResponse(
            snapshot: snapshot,
            rawContent: rawContent,
            mode: mode,
            deltaSinceRev: deltaSinceRev,
            maxTokens: maxTokens
        )
    }

    /// Async live page reader that awaits real Chromium CDP responses (`Accessibility.getFullAXTree`,
    /// `Runtime.evaluate`, and `DOMSnapshot.captureSnapshot`) instead of falling back to a single
    /// document-title stub when live CEF delivers DevTools results asynchronously.
    /// Preserves strict Zero-AI blocking, SidePanel `Allow AI Read` gating, monotonic `axtree_rev`,
    /// and Delta Diffing.
    public func readPageAsync(
        targetID: String,
        mode: ReadMode,
        deltaSinceRev: UInt64? = nil,
        maxTokens: UInt32 = 2048,
        timeoutSeconds: TimeInterval = 3.5
    ) async throws -> ReadPageResponse {
        var snapshot = resolveTargetSnapshot(for: targetID)
        notifyAiTargetActivity(targetID: snapshot?.targetID ?? targetID, source: "AI")
        let isSidePanel = (targetID == DualTargetConstants.sidePanelTargetID || snapshot?.kind == .sidePanel)

        // 1. Strict Zero-AI & SidePanel AI-Read gate BEFORE touching CEF or waiting on load.
        if isSidePanel {
            if let snapshot, !snapshot.aiReadEnabled {
                throw PrismError.SidePanelAiDisabled(
                    message: "SidePanel AI Read is disabled in macOS SidePanelController"
                )
            }
            if let snapshot, isZeroAiBlocked(url: snapshot.url) {
                throw PrismError.ZeroAiDomain(
                    message: "SidePanel URL \(snapshot.url) is blocked by Zero-AI policy"
                )
            }
        } else if let snapshot, isZeroAiBlocked(url: snapshot.url) {
            throw PrismError.ZeroAiDomain(
                message: "MainTab URL \(snapshot.url) is blocked by Zero-AI policy"
            )
        }

        // 2. If a live CEF host is still finishing initial page load (e.g. immediately after
        // `prism_open_tab`), wait briefly (up to 2.5s) so SPA/DOM content settles before capture.
        let resolvedHostID = isSidePanel
            ? DualTargetConstants.sidePanelTargetID
            : (snapshot?.targetID ?? targetID)
        if let handle = hostProvider?.cefHostHandle(for: resolvedHostID) ?? hostProvider?.cefHostHandle(for: targetID),
           !prism_cef_host_is_torn_down(handle),
           prism_cef_runtime_backend_kind() == .liveCef
        {
            await waitBrieflyForLiveLoadCompletion(handle: handle, maxWaitSeconds: 2.5)
            snapshot = resolveTargetSnapshot(for: targetID) ?? snapshot
            if let refreshed = snapshot, isZeroAiBlocked(url: refreshed.url) {
                throw PrismError.ZeroAiDomain(
                    message: "Target URL \(refreshed.url) is blocked by Zero-AI policy"
                )
            }
        }

        // 3. SidePanel path: enforce Rust core policy/taint first, then overlay live async CDP content.
        if isSidePanel {
            let rustResponse = try coreService.readPage(
                ReadPageRequest(
                    targetId: DualTargetConstants.sidePanelTargetID,
                    mode: mode,
                    deltaSinceRev: deltaSinceRev,
                    maxTokens: maxTokens
                )
            )
            let cdpContent = await captureOptionalCdpContentAsync(
                targetID: DualTargetConstants.sidePanelTargetID,
                mode: mode,
                timeoutSeconds: timeoutSeconds
            )
            let baseContent = selectBestContent(
                cdpPayload: cdpContent,
                fallbackMarkdown: hostProvider?.readerMarkdownFallback(for: DualTargetConstants.sidePanelTargetID),
                rustContent: rustResponse.content,
                mode: mode
            )

            var finalContent = baseContent
            var finalIsDelta = rustResponse.isDelta

            if mode == .axTree, let cdpContent, !cdpContent.isEmpty {
                let currentURL = snapshot?.url ?? ""
                if !currentURL.isEmpty && currentURL != sidePanelLastURL {
                    sidePanelLastURL = currentURL
                    sidePanelCdpSnapshotsByRev.removeAll()
                }
                let currentLines = Self.normalizedSnapshotLines(from: cdpContent)
                if !rustResponse.isDelta,
                   let baseRev = deltaSinceRev,
                   let previousLines = sidePanelCdpSnapshotsByRev[baseRev]
                {
                    finalContent = Self.computeDeltaContent(
                        previousLines: previousLines,
                        currentLines: currentLines,
                        baseRev: baseRev,
                        nextRev: rustResponse.axtreeRev
                    )
                    finalIsDelta = true
                }
                sidePanelCdpSnapshotsByRev[rustResponse.axtreeRev] = currentLines
                if sidePanelCdpSnapshotsByRev.count > 32,
                   let oldest = sidePanelCdpSnapshotsByRev.keys.min()
                {
                    sidePanelCdpSnapshotsByRev.removeValue(forKey: oldest)
                }
            }

            let boundedContent = Self.truncateContent(finalContent, maxTokens: maxTokens)
            return ReadPageResponse(
                targetId: rustResponse.targetId,
                axtreeRev: rustResponse.axtreeRev,
                content: boundedContent,
                estimatedTokens: Self.estimateTokens(for: boundedContent, fallback: rustResponse.estimatedTokens),
                isDelta: finalIsDelta
            )
        }

        // 4. MainTab path: when a live CEF host exists, prefer real async CDP extraction so
        // live web pages return full semantic body & interactive nodes instead of a title-only stub.
        let cdpTargetID = snapshot?.targetID ?? targetID
        let liveCdpContent = await captureOptionalCdpContentAsync(
            targetID: cdpTargetID,
            mode: mode,
            timeoutSeconds: timeoutSeconds
        )

        if let liveCdpContent, !liveCdpContent.isEmpty, let snapshot {
            return buildMainTabReadResponse(
                snapshot: snapshot,
                rawContent: liveCdpContent,
                mode: mode,
                deltaSinceRev: deltaSinceRev,
                maxTokens: maxTokens
            )
        }

        // Fallback to Rust core or bridge-host synchronous snapshot when no live CDP payload was returned.
        return try readPage(
            targetID: targetID,
            mode: mode,
            deltaSinceRev: deltaSinceRev,
            maxTokens: maxTokens
        )
    }

    /// Executes an agent action through `PrismCoreService.executeAction` (preserving strict
    /// `axtree_rev` lock, Red-tier NSPanel callback, and Cross-Origin Taint Tracking) and
    /// dispatches visual input via Hook 3 CDP when a live host handle is present.
    ///
    /// For Swift-hosted main tabs not yet registered in Rust `BrowserState`, enforces the complete
    /// defense-in-depth gate before ANY CDP dispatch:
    /// 1. Zero-AI domain block on current and destination URLs (`PrismError.ZeroAiDomain`).
    /// 2. Monotonic `axtree_rev` revision lock (`PrismError.StaleAxTreeRev`).
    /// 3. Strict URL scheme validation for `.navigate` (`PrismError.DslStaticCheckFailed`).
    /// 4. `RedActionSurfaceGuard` evaluation covering sensitive inputs, mutating HTTP methods,
    ///    anti-obfuscated English/Chinese payment/deletion keywords, and cross-origin / `@sidepanel`
    ///    cross-pane taint (`PrismError.TaintCrossOrigin` / `PrismError.UserRejectedRedAction`).
    public func executeAction(
        _ request: ActionRequest,
        visualPoint: CGPoint? = nil,
        surfaceMetadata: ActionSurfaceMetadata? = nil
    ) throws -> ActionResult {
        notifyAiTargetActivity(targetID: request.targetId, source: "AI")
        let result = try authorizeAndCommitAction(
            request,
            surfaceMetadata: surfaceMetadata
        )
        dispatchOptionalCdpInput(for: request, visualPoint: visualPoint)
        return result
    }

    /// Async live-DOM action executor preserving every security gate of `executeAction(...)`
    /// (Zero-AI, SidePanel `Allow AI Read`, `axtree_rev` lock, `RedActionSurfaceGuard`, and Rust core)
    /// while resolving `nodeId` to the real Chromium DOM element (`DOM.resolveNode` + `Runtime.callFunctionOn`
    /// or non-invasive `window.__prismNodeMap`) for accurate `click` coordinates, `type` input focus,
    /// `<select>` option selection with `input`/`change` events, and CDP `Input.dispatchKeyEvent`.
    public func executeActionAsync(
        _ request: ActionRequest,
        visualPoint: CGPoint? = nil,
        surfaceMetadata: ActionSurfaceMetadata? = nil,
        timeoutSeconds: TimeInterval = 2.0
    ) async throws -> ActionResult {
        notifyAiTargetActivity(targetID: request.targetId, source: "AI")
        let result = try authorizeAndCommitAction(
            request,
            surfaceMetadata: surfaceMetadata
        )
        await dispatchLiveCdpActionAsync(
            for: request,
            visualPoint: visualPoint,
            timeoutSeconds: timeoutSeconds
        )
        return result
    }

    private func authorizeAndCommitAction(
        _ request: ActionRequest,
        surfaceMetadata: ActionSurfaceMetadata?
    ) throws -> ActionResult {
        let snapshot = resolveTargetSnapshot(for: request.targetId)

        if request.targetId == DualTargetConstants.sidePanelTargetID || snapshot?.kind == .sidePanel {
            if let snapshot, !snapshot.aiReadEnabled {
                throw PrismError.SidePanelAiDisabled(
                    message: "SidePanel AI actions are disabled while Allow AI Read is off"
                )
            }
            if let snapshot, isZeroAiBlocked(url: snapshot.url) {
                throw PrismError.ZeroAiDomain(
                    message: "SidePanel URL \(snapshot.url) is blocked by Zero-AI policy"
                )
            }
            if let surfaceMetadata {
                let surfaceTargetUrl = (request.action == .navigate ? request.value : nil)
                    ?? snapshot?.url
                    ?? ""
                _ = try surfaceGuard.authorizeSurfaceAction(
                    SurfaceActionDescriptor(
                        targetId: DualTargetConstants.sidePanelTargetID,
                        targetUrl: surfaceTargetUrl,
                        targetPane: .sidePanel,
                        action: request.action,
                        elementLabel: surfaceMetadata.elementLabel,
                        inputType: surfaceMetadata.inputType,
                        httpMethod: surfaceMetadata.httpMethod,
                        sourceOrigin: request.sourceOrigin,
                        sourcePane: surfaceMetadata.sourcePane,
                        value: request.value
                    )
                )
            }
            return try coreService.executeAction(request)
        }

        if let snapshot, isZeroAiBlocked(url: snapshot.url) {
            throw PrismError.ZeroAiDomain(
                message: "MainTab URL \(snapshot.url) is blocked by Zero-AI policy"
            )
        }

        let validatedNavURL: String?
        if request.action == .navigate {
            let dest = try Self.validateNavigationURL(request.value)
            if dest != "about:blank" && isZeroAiBlocked(url: dest) {
                throw PrismError.ZeroAiDomain(
                    message: "Destination URL \(dest) is blocked by Zero-AI policy"
                )
            }
            validatedNavURL = dest
        } else {
            validatedNavURL = nil
        }

        do {
            let result = try coreService.executeAction(request)
            recordObservedRevision(
                for: snapshot?.targetID ?? request.targetId,
                rev: result.newAxtreeRev,
                url: validatedNavURL ?? snapshot?.url ?? ""
            )
            return result
        } catch let error as PrismError {
            guard case .TargetNotFound = error else {
                throw error
            }
        }

        guard let snapshot else {
            throw PrismError.TargetNotFound(message: "Target \(request.targetId) not found")
        }

        // Enforce strict monotonic `axtree_rev` lock before any security prompt or CDP dispatch.
        let key = canonicalMainTabKey(for: snapshot.targetID)
        var revState = mainTabRevisions[key] ?? MainTabRevisionState(currentRev: 1, url: snapshot.url)
        if request.axtreeRev != revState.currentRev {
            throw PrismError.StaleAxTreeRev(
                message: "Stale axtree_rev \(request.axtreeRev); expected \(revState.currentRev) for \(snapshot.targetID)"
            )
        }

        // Enforce Red-tier NSPanel confirmation and cross-origin / cross-pane Taint Tracking via
        // `RedActionSurfaceGuard` BEFORE dispatching any CDP input (0 bypass, 0 CDP dispatch on reject).
        let effectiveElementLabel: String?
        if request.action == .navigate, let dest = validatedNavURL {
            let navPathLabel = Self.navigationRiskLabel(for: dest)
            if let explicitLabel = surfaceMetadata?.elementLabel, !explicitLabel.isEmpty {
                effectiveElementLabel = navPathLabel.map { "\(explicitLabel) \($0)" } ?? explicitLabel
            } else {
                effectiveElementLabel = navPathLabel
            }
        } else if let explicitLabel = surfaceMetadata?.elementLabel, !explicitLabel.isEmpty {
            effectiveElementLabel = explicitLabel
        } else if request.action != .scroll {
            effectiveElementLabel = request.value
        } else {
            effectiveElementLabel = nil
        }

        let guardTargetURL = validatedNavURL ?? snapshot.url
        let evaluatedTier = try surfaceGuard.authorizeSurfaceAction(
            SurfaceActionDescriptor(
                targetId: snapshot.targetID,
                targetUrl: guardTargetURL,
                targetPane: .mainTab,
                action: request.action,
                elementLabel: effectiveElementLabel,
                inputType: surfaceMetadata?.inputType,
                httpMethod: surfaceMetadata?.httpMethod,
                sourceOrigin: request.sourceOrigin,
                sourcePane: surfaceMetadata?.sourcePane,
                value: request.value
            )
        )

        revState.currentRev = max(revState.currentRev &+ 1, 1)
        if let dest = validatedNavURL {
            revState.url = dest
            revState.snapshotsByRev.removeAll()
            revState.indexedElements.removeAll()
        }
        mainTabRevisions[key] = revState

        return ActionResult(
            executed: true,
            evaluatedTier: evaluatedTier,
            newAxtreeRev: revState.currentRev,
            message: "Dispatched \(request.action) on \(snapshot.targetID) via DualTargetCdpBridge"
        )
    }

    /// Executes a Browser Action DSL script on Rust `PrismCoreService.runDsl` (which always runs
    /// full EBNF parsing and static safety verification first), and seamlessly executes statically
    /// verified statements against live macOS `TabManager` / `SidePanelController` targets when the
    /// headless Rust target map does not host live UI tabs.
    public func runDsl(source: String, maxSteps: UInt8) throws -> [ActionResult] {
        do {
            let results = try coreService.runDsl(source: source, maxSteps: maxSteps)
            if results.contains(where: \.executed) {
                forwardExecutedDslNavigationsToLiveHost(from: source)
            }
            return results
        } catch let error as PrismError {
            guard case .TargetNotFound = error else {
                throw error
            }
        }
        return try executeStaticallyVerifiedLiveDsl(source: source, maxSteps: maxSteps)
    }

    /// Async Browser Action DSL executor that uses `readPageAsync` and `executeActionAsync`
    /// when running verified DSL steps against live Chromium CEF targets.
    public func runDslAsync(
        source: String,
        maxSteps: UInt8,
        timeoutSeconds: TimeInterval = 2.0
    ) async throws -> [ActionResult] {
        do {
            let results = try coreService.runDsl(source: source, maxSteps: maxSteps)
            if results.contains(where: \.executed) {
                forwardExecutedDslNavigationsToLiveHost(from: source)
            }
            return results
        } catch let error as PrismError {
            guard case .TargetNotFound = error else {
                throw error
            }
        }
        return try await executeStaticallyVerifiedLiveDslAsync(
            source: source,
            maxSteps: maxSteps,
            timeoutSeconds: timeoutSeconds
        )
    }

    // MARK: - Internal Helpers

    private func resolveLiveCefHost(
        for targetID: String,
        enforceAiPolicy: Bool
    ) throws -> (OpaquePointer, PrismCefTargetKind, DualTargetHostSnapshot?) {
        let snapshot = resolveTargetSnapshot(for: targetID)
        let isSidePanel = (targetID == DualTargetConstants.sidePanelTargetID) || (snapshot?.kind == .sidePanel)

        if enforceAiPolicy {
            if isSidePanel, let snapshot, !snapshot.aiReadEnabled {
                throw PrismError.SidePanelAiDisabled(
                    message: "SidePanel CDP access denied while Allow AI Read is disabled"
                )
            }
            if let snapshot, isZeroAiBlocked(url: snapshot.url) {
                throw PrismError.ZeroAiDomain(
                    message: "CDP access denied for Zero-AI URL \(snapshot.url)"
                )
            }
        }

        guard let handle = hostProvider?.cefHostHandle(for: targetID),
              !prism_cef_host_is_torn_down(handle)
        else {
            throw PrismError.TargetNotFound(
                message: "No live PrismCefHostHandle available for \(targetID)"
            )
        }

        let expectedKind: PrismCefTargetKind = isSidePanel ? .sidePanel : .mainTab
        return (handle, expectedKind, snapshot)
    }

    private func ensureObserverAttached(to handle: OpaquePointer) -> AttachedHostEntry {
        let key = UInt(bitPattern: handle)
        if let existing = attachedHostsByPointer[key] {
            return existing
        }
        let observer = CdpObserverBox()
        let token = CdpObserverRegistry.shared.register(observer)
        let rawCtx = UnsafeMutableRawPointer(bitPattern: token)
        prism_cef_host_register_cdp_response_callback(
            handle,
            prismDualTargetCdpResponseCallback,
            rawCtx
        )
        let entry = AttachedHostEntry(token: token, observer: observer)
        attachedHostsByPointer[key] = entry
        return entry
    }

    private func dispatchCdpOnHandleSync(
        handle: OpaquePointer,
        logicalTargetID: String,
        targetKind: PrismCefTargetKind,
        method: String,
        paramsJSON: String
    ) throws -> CdpDispatchRecord {
        let entry = ensureObserverAttached(to: handle)
        entry.observer.beginSyncCapture(method: method)

        let messageID: Int32 = method.withCString { methodPtr in
            paramsJSON.withCString { paramsPtr in
                prism_cef_host_dispatch_cdp(handle, targetKind, methodPtr, paramsPtr)
            }
        }

        let response = entry.observer.finishSyncCapture(messageID: messageID)
        let record = CdpDispatchRecord(
            targetID: logicalTargetID,
            targetKind: targetKind,
            method: method,
            paramsJSON: paramsJSON,
            messageID: messageID,
            response: response
        )
        appendDispatchRecord(record)
        return record
    }

    private func appendDispatchRecord(_ record: CdpDispatchRecord) {
        dispatchHistory.append(record)
        if dispatchHistory.count > 256 {
            dispatchHistory.removeFirst(dispatchHistory.count - 256)
        }
    }

    private func captureOptionalCdpContent(targetID: String, mode: ReadMode) -> String? {
        let record: CdpDispatchRecord?
        switch mode {
        case .axTree:
            record = try? getFullAXTree(targetID: targetID)
        case .reader:
            record = try? captureDOMSnapshot(targetID: targetID)
        }
        guard let response = record?.response, response.ok, let payload = response.payloadJSON else {
            return nil
        }
        if mode == .axTree, let parsed = Self.extractReadableContentWithIndex(fromCdpPayload: payload, mode: .axTree) {
            if !parsed.elements.isEmpty {
                storeIndexedElements(parsed.elements, for: targetID)
            }
            return parsed.content
        }
        return Self.extractReadableContent(fromCdpPayload: payload, mode: mode)
    }

    private func waitBrieflyForLiveLoadCompletion(
        handle: OpaquePointer,
        maxWaitSeconds: TimeInterval
    ) async {
        let deadline = Date().addingTimeInterval(max(0.0, maxWaitSeconds))
        while !prism_cef_host_is_torn_down(handle),
              prism_cef_host_is_loading(handle),
              Date() < deadline
        {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Asynchronously extracts live page content from Chromium via CDP:
    /// - `.axTree`: awaits `Accessibility.getFullAXTree`, and if empty or single-root-node only
    ///   (e.g. dynamic SPA), supplements with a structured DOM outline via `Runtime.evaluate`.
    /// - `.reader`: awaits clean structured Markdown via `Runtime.evaluate`, falling back to
    ///   `DOMSnapshot.captureSnapshot`.
    private func captureOptionalCdpContentAsync(
        targetID: String,
        mode: ReadMode,
        timeoutSeconds: TimeInterval
    ) async -> String? {
        guard hostProvider?.cefHostHandle(for: targetID) != nil
                || hostProvider?.cefHostHandle(for: DualTargetConstants.activeTabTargetID) != nil
        else {
            return nil
        }

        let perCallTimeout = max(0.5, min(timeoutSeconds, 4.0))

        switch mode {
        case .axTree:
            if let axRecord = try? await dispatchCdp(
                targetID: targetID,
                method: "Accessibility.getFullAXTree",
                paramsJSON: "{}",
                timeoutSeconds: perCallTimeout
            ),
               let response = axRecord.response,
               response.ok,
               let payload = response.payloadJSON,
               let parsed = Self.extractReadableContentWithIndex(fromCdpPayload: payload, mode: .axTree)
            {
                var extracted = parsed.content
                let lineCount = Self.normalizedSnapshotLines(from: extracted).count
                if lineCount >= 3 {
                    if !parsed.elements.isEmpty {
                        storeIndexedElements(parsed.elements, for: targetID)
                    }
                    // For canvas-rendered apps (e.g. Lark Sheets, Google Sheets, Figma), AXTree
                    // often exposes only outer toolbar chrome or stale loading placeholders.
                    // Run a lightweight canvas/iframe diagnostic so AI never misdiagnoses a
                    // rendered canvas spreadsheet as a blank/loading screen.
                    if let canvasBanner = await captureCanvasPageDiagnosticsAsync(
                        targetID: targetID,
                        timeoutSeconds: min(perCallTimeout, 1.5)
                    ), !canvasBanner.isEmpty {
                        extracted = "\(canvasBanner)\n\n\(extracted)"
                    }
                    return extracted
                }
                // Sparse AXTree (e.g. root node only on JS-heavy SPA): enrich via live DOM outline.
                if let domOutline = await captureLiveDomOutlineViaRuntimeEvaluate(
                    targetID: targetID,
                    mode: .axTree,
                    timeoutSeconds: perCallTimeout
                ),
                   Self.normalizedSnapshotLines(from: domOutline).count > lineCount
                {
                    let outlineIndex = Self.extractDomOutlineElementIndex(from: domOutline)
                    if !outlineIndex.isEmpty {
                        storeIndexedElements(outlineIndex, for: targetID)
                    }
                    return domOutline
                }
                if !parsed.elements.isEmpty {
                    storeIndexedElements(parsed.elements, for: targetID)
                }
                if let canvasBanner = await captureCanvasPageDiagnosticsAsync(
                    targetID: targetID,
                    timeoutSeconds: min(perCallTimeout, 1.5)
                ), !canvasBanner.isEmpty {
                    extracted = "\(canvasBanner)\n\n\(extracted)"
                }
                return extracted
            }

            if let domOutline = await captureLiveDomOutlineViaRuntimeEvaluate(
                targetID: targetID,
                mode: .axTree,
                timeoutSeconds: perCallTimeout
            ) {
                let outlineIndex = Self.extractDomOutlineElementIndex(from: domOutline)
                if !outlineIndex.isEmpty {
                    storeIndexedElements(outlineIndex, for: targetID)
                }
                return domOutline
            }
            return nil

        case .reader:
            if let evaluated = await captureLiveDomOutlineViaRuntimeEvaluate(
                targetID: targetID,
                mode: .reader,
                timeoutSeconds: perCallTimeout
            ),
               !evaluated.isEmpty
            {
                return evaluated
            }

            if let snapRecord = try? await dispatchCdp(
                targetID: targetID,
                method: "DOMSnapshot.captureSnapshot",
                paramsJSON: Self.encodeJSON(["computedStyles": [String]()]),
                timeoutSeconds: perCallTimeout
            ),
               let response = snapRecord.response,
               response.ok,
               let payload = response.payloadJSON
            {
                return Self.extractReadableContent(fromCdpPayload: payload, mode: .reader)
            }
            return nil
        }
    }

    private func captureLiveDomOutlineViaRuntimeEvaluate(
        targetID: String,
        mode: ReadMode,
        timeoutSeconds: TimeInterval
    ) async -> String? {
        let expression = (mode == .reader)
            ? Self.liveReaderExtractionJS
            : Self.liveAxOutlineExtractionJS
        let params: [String: Any] = [
            "expression": expression,
            "returnByValue": true,
            "awaitPromise": false,
        ]
        guard let record = try? await dispatchCdp(
            targetID: targetID,
            method: "Runtime.evaluate",
            paramsJSON: Self.encodeJSON(params),
            timeoutSeconds: timeoutSeconds
        ),
              let response = record.response,
              response.ok,
              let payload = response.payloadJSON
        else {
            return nil
        }
        return Self.extractRuntimeEvaluateStringValue(fromCdpPayload: payload)
    }

    /// Parses CDP `Runtime.evaluate` JSON (`{"result":{"type":"string","value":"..."}}`).
    public static func extractRuntimeEvaluateStringValue(fromCdpPayload payload: String) -> String? {
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        if let result = object["result"] as? [String: Any] {
            if let value = result["value"] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            if let nested = result["result"] as? [String: Any],
               let value = nested["value"] as? String
            {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
        }
        if let direct = object["value"] as? String {
            let trimmed = direct.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    private func captureCanvasPageDiagnosticsAsync(
        targetID: String,
        timeoutSeconds: TimeInterval
    ) async -> String? {
        let params: [String: Any] = [
            "expression": Self.liveCanvasDiagnosticsJS,
            "returnByValue": true,
            "awaitPromise": false,
        ]
        guard let record = try? await dispatchCdp(
            targetID: targetID,
            method: "Runtime.evaluate",
            paramsJSON: Self.encodeJSON(params),
            timeoutSeconds: timeoutSeconds
        ),
              let response = record.response,
              response.ok,
              let payload = response.payloadJSON
        else {
            return nil
        }
        return Self.extractRuntimeEvaluateStringValue(fromCdpPayload: payload)
    }

    /// Lightweight diagnostic detecting `<canvas>`-rendered web apps (Lark Sheets, Google Sheets,
    /// Excel Online, Figma, Miro) across the top document and same-origin iframes, returning a clear
    /// structured notice + active sheet/cell metadata so AI calls `prism_screenshot_viewport` or
    /// `prism_capture_screenshot` instead of falsely assuming the page is still loading.
    public static let liveCanvasDiagnosticsJS: String = """
    (function(){
      try{
        var collectDocs=function(rootDoc,acc,depth){
          if(!rootDoc||depth>3){return;}
          acc.push(rootDoc);
          var iframes=rootDoc.querySelectorAll?rootDoc.querySelectorAll('iframe'):[];
          for(var i=0;i<iframes.length&&acc.length<12;i++){
            try{
              var cd=iframes[i].contentDocument;
              if(cd&&cd.documentElement){collectDocs(cd,acc,depth+1);}
            }catch(_e){}
          }
        };
        var docs=[];
        collectDocs(document,docs,0);
        var vw=Math.max(window.innerWidth||0,1);
        var vh=Math.max(window.innerHeight||0,1);
        var largeCanvases=[];
        var formulaHints=[];
        var activeSheetTabs=[];
        for(var d=0;d<docs.length;d++){
          var doc=docs[d];
          var canvases=doc.querySelectorAll?doc.querySelectorAll('canvas'):[];
          for(var c=0;c<canvases.length;c++){
            var cv=canvases[c];
            var st=window.getComputedStyle?window.getComputedStyle(cv):null;
            if(st&&(st.display==='none'||st.visibility==='hidden'||st.opacity==='0')){continue;}
            var r=cv.getBoundingClientRect?cv.getBoundingClientRect():{width:0,height:0};
            var w=Math.max(r.width||0,cv.clientWidth||0);
            var h=Math.max(r.height||0,cv.clientHeight||0);
            if(w>=300&&h>=200){
              largeCanvases.push(Math.round(w)+'x'+Math.round(h));
            }
          }
          var inputs=doc.querySelectorAll?doc.querySelectorAll('input[type="text"],[role="textbox"],[contenteditable="true"],[class*="formula"],[class*="cell-address"],[class*="name-box"]'):[];
          for(var k=0;k<inputs.length&&formulaHints.length<6;k++){
            var inp=inputs[k];
            var val=String(inp.value!==undefined&&inp.value!==null?inp.value:(inp.innerText||inp.textContent||'')).replace(/\\s+/g,' ').trim();
            if(val&&val.length<=160&&formulaHints.indexOf(val)<0){
              var cls=String(inp.className||'')+' '+String(inp.getAttribute&&inp.getAttribute('aria-label')||'');
              if(/formula|cell|name-box|address|bar|fx|sheet|input/i.test(cls)||/^[A-Z]{1,3}[0-9]{1,6}(:[A-Z]{1,3}[0-9]{1,6})?$/.test(val)){
                formulaHints.push(val);
              }
            }
          }
          var tabs=doc.querySelectorAll?doc.querySelectorAll('[role="tab"],[class*="sheet-tab"],[class*="tab-item"]'):[];
          for(var t=0;t<tabs.length&&activeSheetTabs.length<8;t++){
            var tb=tabs[t];
            var label=String(tb.innerText||tb.textContent||'').replace(/\\s+/g,' ').trim();
            if(label&&label.length<=48&&activeSheetTabs.indexOf(label)<0){
              activeSheetTabs.push(label);
            }
          }
        }
        if(largeCanvases.length===0){return '';}
        var lines=[
          '[Prism Canvas-Rendered Page Notice]',
          'This page has finished rendering its primary content inside HTML <canvas> ('+largeCanvases.slice(0,4).join(', ')+'; viewport '+Math.round(vw)+'x'+Math.round(vh)+'), typical of spreadsheets/editors (Lark Sheets, Google Sheets, Excel Online, Figma).',
          'DOM/AX text extraction only sees outer chrome/toolbars and cannot read cells painted on <canvas>. DO NOT assume the page is still loading or blank.',
          'ACTION REQUIRED: Call `prism_screenshot_viewport` (or `prism_capture_screenshot`) on this target_id now to visually read the rendered cells, rows, and values directly as an image.'
        ];
        if(activeSheetTabs.length>0){lines.push('Detected sheet tabs: '+activeSheetTabs.join(' | '));}
        if(formulaHints.length>0){lines.push('Detected cell/formula bar values: '+formulaHints.join(' | '));}
        return lines.join('\\n');
      }catch(e){return '';}
    })()
    """

    public static let liveReaderExtractionJS: String = """
    (function(){
      try{
        var title=String(document.title||'').trim();
        var url=String(location.href||'');
        var out=[];
        if(title){out.push('# '+title);}
        if(url){out.push('URL: '+url);}
        out.push('');
        var seen={};
        var totalChars=0;
        var maxChars=28000;
        var collectDocs=function(rootDoc,acc,depth){
          if(!rootDoc||depth>3){return;}
          acc.push(rootDoc);
          var iframes=rootDoc.querySelectorAll?rootDoc.querySelectorAll('iframe'):[];
          for(var i=0;i<iframes.length&&acc.length<12;i++){
            try{
              var cd=iframes[i].contentDocument;
              if(cd&&cd.documentElement){collectDocs(cd,acc,depth+1);}
            }catch(_e){}
          }
        };
        var isVisible=function(el){
          if(!el||el.nodeType!==1){return false;}
          if(el.hidden||el.getAttribute('aria-hidden')==='true'){return false;}
          var st=window.getComputedStyle?window.getComputedStyle(el):null;
          if(st&&(st.display==='none'||st.visibility==='hidden'||st.opacity==='0')){return false;}
          var r=el.getBoundingClientRect?el.getBoundingClientRect():{width:0,height:0};
          if(r.width<=0&&r.height<=0&&!document.hidden&&((window.innerWidth||0)>0)){return false;}
          var ident=(String(el.id||'')+' '+(typeof el.className==='string'?el.className:'')).toLowerCase();
          if(/(^|[-_\\s])(skeleton|loading-mask|splash-loading|page-loading)([-_\\s]|$)/.test(ident)){return false;}
          return true;
        };
        var pushLine=function(line){
          var clean=String(line||'').replace(/[\\t\\r\\n]+/g,' ').replace(/\\s{2,}/g,' ').trim();
          if(!clean||clean.length<2||seen[clean]){return;}
          seen[clean]=true;
          out.push(clean);
          totalChars+=clean.length+1;
        };
        var docs=[];
        collectDocs(document,docs,0);
        var largeCanvases=[];
        for(var d=0;d<docs.length;d++){
          var canvases=docs[d].querySelectorAll?docs[d].querySelectorAll('canvas'):[];
          for(var c=0;c<canvases.length;c++){
            var cv=canvases[c];
            var cst=window.getComputedStyle?window.getComputedStyle(cv):null;
            if(cst&&(cst.display==='none'||cst.visibility==='hidden'||cst.opacity==='0')){continue;}
            var cr=cv.getBoundingClientRect?cv.getBoundingClientRect():{width:0,height:0};
            var cw=Math.max(cr.width||0,cv.clientWidth||0);
            var ch=Math.max(cr.height||0,cv.clientHeight||0);
            if(cw>=300&&ch>=200){largeCanvases.push(Math.round(cw)+'x'+Math.round(ch));}
          }
        }
        if(largeCanvases.length>0){
          pushLine('[Prism Canvas-Rendered Page Notice] Primary content is rendered on <canvas> ('+largeCanvases.slice(0,4).join(', ')+'; e.g. Lark Sheets, Google Sheets, Figma). DOM text only reflects outer toolbars; call `prism_screenshot_viewport` or `prism_capture_screenshot` to visually inspect all rendered spreadsheet cells and content.');
        }
        var selector='h1,h2,h3,h4,h5,h6,p,li,blockquote,pre,td,th,[role="gridcell"],[role="cell"],[role="columnheader"],[role="rowheader"],a[href],button';
        var scanRoot=function(root){
          if(!root||!root.querySelectorAll){return;}
          var nodes=root.querySelectorAll(selector);
          for(var i=0;i<nodes.length&&totalChars<maxChars;i++){
            var el=nodes[i];
            if(!isVisible(el)){continue;}
            var tag=el.tagName.toLowerCase();
            var txt=String(el.innerText||el.textContent||'').replace(/[\\t\\r\\n]+/g,' ').replace(/\\s{2,}/g,' ').trim();
            if(!txt||txt.length<2){continue;}
            if(/^h[1-6]$/.test(tag)){
              var lvl=parseInt(tag.charAt(1),10)||2;
              pushLine(new Array(lvl+1).join('#')+' '+txt);
            }else if(tag==='a'){
              var href=el.href||'';
              if(href&&/^https?:\\/\\//i.test(href)&&txt.length<=120){
                pushLine('- ['+txt+']('+href+')');
              }
            }else if(tag==='li'){
              pushLine('- '+txt);
            }else if(tag==='button'){
              if(txt.length<=80){pushLine('[Button: '+txt+']');}
            }else{
              pushLine(txt);
            }
          }
        };
        for(var d2=0;d2<docs.length&&totalChars<maxChars;d2++){
          var mainRoot=(d2===0?(docs[d2].querySelector('main,article,[role="main"]')||docs[d2].body):docs[d2].body);
          scanRoot(mainRoot);
          var allEls=mainRoot&&mainRoot.querySelectorAll?mainRoot.querySelectorAll('*'):[];
          for(var s=0;s<allEls.length&&totalChars<maxChars;s++){
            if(allEls[s].shadowRoot){scanRoot(allEls[s].shadowRoot);}
          }
        }
        var bodyRoot=document.querySelector('main,article,[role="main"]')||document.body;
        if(out.length<=4&&bodyRoot&&bodyRoot.innerText){
          var rawLines=String(bodyRoot.innerText).split(/\\r?\\n/);
          for(var j=0;j<rawLines.length&&totalChars<maxChars;j++){
            pushLine(rawLines[j]);
          }
        }
        return out.join('\\n');
      }catch(e){return '';}
    })()
    """

    public static let liveAxOutlineExtractionJS: String = """
    (function(){
      try{
        var title=String(document.title||'').trim();
        var url=String(location.href||'');
        var lines=['[1] document "'+title.replace(/"/g,'\\\\"')+'" ('+url+')'];
        var nodeMap=Object.create(null);
        nodeMap[1]=document.documentElement||document.body;
        var idx=2;
        var seen={};
        var collectDocs=function(rootDoc,acc,depth){
          if(!rootDoc||depth>3){return;}
          acc.push(rootDoc);
          var iframes=rootDoc.querySelectorAll?rootDoc.querySelectorAll('iframe'):[];
          for(var i=0;i<iframes.length&&acc.length<12;i++){
            try{
              var cd=iframes[i].contentDocument;
              if(cd&&cd.documentElement){collectDocs(cd,acc,depth+1);}
            }catch(_e){}
          }
        };
        var isVisible=function(el){
          if(!el||el.nodeType!==1){return false;}
          if(el.hidden||el.getAttribute('aria-hidden')==='true'){return false;}
          var st=window.getComputedStyle?window.getComputedStyle(el):null;
          if(st&&(st.display==='none'||st.visibility==='hidden'||st.opacity==='0')){return false;}
          var r=el.getBoundingClientRect?el.getBoundingClientRect():{width:0,height:0};
          if(r.width<=0&&r.height<=0&&!document.hidden&&((window.innerWidth||0)>0)){return false;}
          return true;
        };
        var labelForInput=function(doc,el){
          var id=el.getAttribute('id');
          if(id&&typeof CSS!=='undefined'&&CSS.escape){
            var lbl=doc.querySelector('label[for="'+CSS.escape(id)+'"]');
            if(lbl){return String(lbl.innerText||lbl.textContent||'').trim();}
          }
          var closest=el.closest?el.closest('label'):null;
          if(closest){return String(closest.innerText||closest.textContent||'').trim();}
          return '';
        };
        var docs=[];
        collectDocs(document,docs,0);
        var largeCanvases=[];
        for(var d=0;d<docs.length;d++){
          var cvs=docs[d].querySelectorAll?docs[d].querySelectorAll('canvas'):[];
          for(var c=0;c<cvs.length;c++){
            var cv=cvs[c];
            var cst=window.getComputedStyle?window.getComputedStyle(cv):null;
            if(cst&&(cst.display==='none'||cst.visibility==='hidden'||cst.opacity==='0')){continue;}
            var cr=cv.getBoundingClientRect?cv.getBoundingClientRect():{width:0,height:0};
            var cw=Math.max(cr.width||0,cv.clientWidth||0);
            var ch=Math.max(cr.height||0,cv.clientHeight||0);
            if(cw>=300&&ch>=200){largeCanvases.push(Math.round(cw)+'x'+Math.round(ch));}
          }
        }
        if(largeCanvases.length>0){
          lines.unshift('[Prism Canvas-Rendered Page Notice] Primary content is painted on <canvas> ('+largeCanvases.slice(0,4).join(', ')+'; e.g. Lark Sheets, Google Sheets, Figma). Call `prism_screenshot_viewport` or `prism_capture_screenshot` to visually read cells and tables instead of assuming the page is loading.');
        }
        var sel='h1,h2,h3,h4,p,li,a[href],button,input,textarea,select,[role="button"],[role="link"],[role="heading"],[role="tab"],[role="menuitem"],[role="combobox"],[role="textbox"],[role="gridcell"],[role="cell"],[contenteditable="true"]';
        for(var d2=0;d2<docs.length&&idx<=240;d2++){
          var doc=docs[d2];
          var els=doc.querySelectorAll?doc.querySelectorAll(sel):[];
          for(var i=0;i<els.length&&idx<=240;i++){
            var el=els[i];
            if(!isVisible(el)){continue;}
            var tag=el.tagName.toLowerCase();
            if(tag==='input'&&String(el.type||'').toLowerCase()==='hidden'){continue;}
            var role=el.getAttribute('role')||'';
            if(!role){
              if(/^h[1-4]$/.test(tag)){role='heading';}
              else if(tag==='a'){role='link';}
              else if(tag==='button'){role='button';}
              else if(tag==='input'||tag==='textarea'){
                var itype=String(el.type||'').toLowerCase();
                if(itype==='submit'||itype==='button'||itype==='reset'){role='button';}
                else if(itype==='checkbox'){role='checkbox';}
                else if(itype==='radio'){role='radio';}
                else if(itype==='search'){role='searchbox';}
                else{role='textbox';}
              }
              else if(tag==='select'){role='combobox';}
              else if(tag==='li'){role='listitem';}
              else if(el.isContentEditable){role='textbox';}
              else{role='text';}
            }
            var isFormEl=(tag==='input'||tag==='textarea'||tag==='select'||el.isContentEditable);
            var rawName=el.getAttribute('aria-label')
              ||(isFormEl?(el.getAttribute('placeholder')||labelForInput(doc,el)||el.getAttribute('title')||el.getAttribute('name')||el.getAttribute('id')||''):'')
              ||el.innerText||el.textContent||el.getAttribute('placeholder')||el.getAttribute('title')||'';
            var name=String(rawName).replace(/[\\t\\r\\n]+/g,' ').replace(/\\s{2,}/g,' ').trim();
            if(!name&&isFormEl){name=tag+(el.type?(':'+el.type):'');}
            if(!name){continue;}
            if(name.length>220){name=name.slice(0,220)+'…';}
            var key=isFormEl?(role+'|'+name+'|'+idx):(role+'|'+name);
            if(seen[key]){continue;}
            seen[key]=true;
            nodeMap[idx]=el;
            var extra='';
            if(tag==='a'&&el.href&&/^https?:\\/\\//i.test(el.href)){extra=' ('+el.href+')';}
            lines.push('['+idx+'] '+role+' "'+name.replace(/"/g,'\\\\"')+'"'+extra);
            idx++;
          }
        }
        window.__prismNodeMap=nodeMap;
        return lines.join('\\n');
      }catch(e){return '';}
    })()
    """

    private struct ResolvedDomTarget {
        let found: Bool
        let centerX: Double
        let centerY: Double
        let width: Double
        let height: Double
        let objectID: String?
        let handledDirectDom: Bool
    }

    private func storeIndexedElements(_ elements: [UInt32: IndexedAxElementRef], for targetID: String) {
        let snapshot = resolveTargetSnapshot(for: targetID)
        if targetID == DualTargetConstants.sidePanelTargetID || snapshot?.kind == .sidePanel {
            sidePanelIndexedElements = elements
            return
        }
        let canonical = canonicalMainTabKey(for: snapshot?.targetID ?? targetID)
        var revState = mainTabRevisions[canonical] ?? MainTabRevisionState(currentRev: 1, url: snapshot?.url ?? "")
        revState.indexedElements = elements
        mainTabRevisions[canonical] = revState
    }

    private func lookupIndexedElement(nodeID: UInt32, targetID: String) -> IndexedAxElementRef? {
        let snapshot = resolveTargetSnapshot(for: targetID)
        if targetID == DualTargetConstants.sidePanelTargetID || snapshot?.kind == .sidePanel {
            return sidePanelIndexedElements[nodeID]
        }
        let canonical = canonicalMainTabKey(for: snapshot?.targetID ?? targetID)
        return mainTabRevisions[canonical]?.indexedElements[nodeID]
    }

    private func dispatchLiveCdpActionAsync(
        for request: ActionRequest,
        visualPoint: CGPoint?,
        timeoutSeconds: TimeInterval
    ) async {
        let perCallTimeout = max(0.4, min(timeoutSeconds, 3.0))
        let indexedRef = request.nodeId.flatMap { lookupIndexedElement(nodeID: $0, targetID: request.targetId) }
        let shouldResolveLiveDom = (request.nodeId != nil)
            && (indexedRef != nil || prism_cef_runtime_backend_kind() == .liveCef)

        // When an AI interacts with a non-active background tab, emulate renderer focus strictly
        // inside that tab's isolated CDP session (refcounted per target so back-to-back clicks/typing
        // never race) WITHOUT switching the user's active tab or stealing macOS window/keyboard focus.
        let targetSnapshot = resolveTargetSnapshot(for: request.targetId)
        let focusKey = targetSnapshot?.targetID ?? request.targetId
        let emulateBackgroundFocus = (targetSnapshot?.isActive == false)
            && (request.action == .click || request.action == .type || request.action == .select || request.action == .pressKey)
            && prism_cef_runtime_backend_kind() == .liveCef
        if emulateBackgroundFocus {
            let nextDepth = (backgroundFocusEmulationDepth[focusKey] ?? 0) + 1
            backgroundFocusEmulationDepth[focusKey] = nextDepth
            if nextDepth == 1 {
                _ = try? await dispatchCdp(
                    targetID: request.targetId,
                    method: "Emulation.setFocusEmulationEnabled",
                    paramsJSON: Self.encodeJSON(["enabled": true]),
                    timeoutSeconds: min(perCallTimeout, 1.0)
                )
            }
        }

        await performLiveCdpActionBodyAsync(
            for: request,
            visualPoint: visualPoint,
            indexedRef: indexedRef,
            shouldResolveLiveDom: shouldResolveLiveDom,
            perCallTimeout: perCallTimeout
        )

        if emulateBackgroundFocus {
            let remaining = max(0, (backgroundFocusEmulationDepth[focusKey] ?? 1) - 1)
            if remaining == 0 {
                backgroundFocusEmulationDepth.removeValue(forKey: focusKey)
                _ = try? await dispatchCdp(
                    targetID: request.targetId,
                    method: "Emulation.setFocusEmulationEnabled",
                    paramsJSON: Self.encodeJSON(["enabled": false]),
                    timeoutSeconds: 0.8
                )
            } else {
                backgroundFocusEmulationDepth[focusKey] = remaining
            }
        }
    }

    private func performLiveCdpActionBodyAsync(
        for request: ActionRequest,
        visualPoint: CGPoint?,
        indexedRef: IndexedAxElementRef?,
        shouldResolveLiveDom: Bool,
        perCallTimeout: TimeInterval
    ) async {

        switch request.action {
        case .click:
            var resolvedPoint = visualPoint
            if resolvedPoint == nil, shouldResolveLiveDom, let nodeID = request.nodeId {
                let target = await performDomElementOperationAsync(
                    targetID: request.targetId,
                    nodeID: nodeID,
                    indexedRef: indexedRef,
                    operation: "prepareClick",
                    value: nil,
                    timeoutSeconds: perCallTimeout
                )
                if target.found {
                    if target.width > 0 && target.height > 0 {
                        resolvedPoint = CGPoint(x: target.centerX, y: target.centerY)
                    } else if target.handledDirectDom {
                        return
                    }
                }
            }
            let point = resolvedPoint ?? CGPoint(x: 160, y: 120)
            _ = try? dispatchMouseEvent(
                targetID: request.targetId,
                type: .mouseMoved,
                x: Double(point.x),
                y: Double(point.y),
                button: .none,
                clickCount: 0
            )
            _ = try? dispatchMouseEvent(
                targetID: request.targetId,
                type: .mousePressed,
                x: Double(point.x),
                y: Double(point.y),
                button: .left,
                clickCount: 1
            )
            _ = try? dispatchMouseEvent(
                targetID: request.targetId,
                type: .mouseReleased,
                x: Double(point.x),
                y: Double(point.y),
                button: .left,
                clickCount: 1
            )

        case .type:
            if shouldResolveLiveDom, let nodeID = request.nodeId {
                let target = await performDomElementOperationAsync(
                    targetID: request.targetId,
                    nodeID: nodeID,
                    indexedRef: indexedRef,
                    operation: "focusForType",
                    value: nil,
                    timeoutSeconds: perCallTimeout
                )
                if target.found && target.width > 0 && target.height > 0 {
                    _ = try? dispatchMouseEvent(
                        targetID: request.targetId,
                        type: .mousePressed,
                        x: target.centerX,
                        y: target.centerY,
                        button: .left,
                        clickCount: 1
                    )
                    _ = try? dispatchMouseEvent(
                        targetID: request.targetId,
                        type: .mouseReleased,
                        x: target.centerX,
                        y: target.centerY,
                        button: .left,
                        clickCount: 1
                    )
                }
            }
            if let text = request.value {
                let insertRecord = try? await dispatchCdp(
                    targetID: request.targetId,
                    method: "Input.insertText",
                    paramsJSON: Self.encodeJSON(["text": text]),
                    timeoutSeconds: perCallTimeout
                )
                if insertRecord?.response?.ok == false,
                   shouldResolveLiveDom,
                   let nodeID = request.nodeId
                {
                    _ = await performDomElementOperationAsync(
                        targetID: request.targetId,
                        nodeID: nodeID,
                        indexedRef: indexedRef,
                        operation: "fallbackSetValue",
                        value: text,
                        timeoutSeconds: perCallTimeout
                    )
                }
            }

        case .select:
            guard let desired = request.value else { return }
            if let nodeID = request.nodeId {
                let target = await performDomElementOperationAsync(
                    targetID: request.targetId,
                    nodeID: nodeID,
                    indexedRef: indexedRef,
                    operation: "selectOption",
                    value: desired,
                    timeoutSeconds: perCallTimeout
                )
                if !target.handledDirectDom, target.found, target.width > 0, target.height > 0 {
                    _ = try? dispatchMouseEvent(
                        targetID: request.targetId,
                        type: .mousePressed,
                        x: target.centerX,
                        y: target.centerY,
                        button: .left,
                        clickCount: 1
                    )
                    _ = try? dispatchMouseEvent(
                        targetID: request.targetId,
                        type: .mouseReleased,
                        x: target.centerX,
                        y: target.centerY,
                        button: .left,
                        clickCount: 1
                    )
                }
            }

        case .pressKey:
            if shouldResolveLiveDom, let nodeID = request.nodeId {
                _ = await performDomElementOperationAsync(
                    targetID: request.targetId,
                    nodeID: nodeID,
                    indexedRef: indexedRef,
                    operation: "focusOnly",
                    value: nil,
                    timeoutSeconds: perCallTimeout
                )
            }
            let keySpec = request.value ?? "Enter"
            _ = try? dispatchKeyEvent(targetID: request.targetId, keySpec: keySpec)

        case .scroll:
            let (deltaX, deltaY, scrollEdge) = Self.parseScrollDirective(request.value)
            if let scrollEdge, prism_cef_runtime_backend_kind() == .liveCef {
                let js = scrollEdge == "top"
                    ? "window.scrollTo({top:0,behavior:'instant'})"
                    : "window.scrollTo({top:document.documentElement.scrollHeight||document.body.scrollHeight||99999,behavior:'instant'})"
                _ = try? await dispatchCdp(
                    targetID: request.targetId,
                    method: "Runtime.evaluate",
                    paramsJSON: Self.encodeJSON(["expression": js, "returnByValue": true]),
                    timeoutSeconds: perCallTimeout
                )
                return
            }
            var point = visualPoint ?? CGPoint(x: 160, y: 120)
            if visualPoint == nil, shouldResolveLiveDom, let nodeID = request.nodeId {
                let target = await performDomElementOperationAsync(
                    targetID: request.targetId,
                    nodeID: nodeID,
                    indexedRef: indexedRef,
                    operation: "prepareClick",
                    value: nil,
                    timeoutSeconds: perCallTimeout
                )
                if target.found && target.width > 0 && target.height > 0 {
                    point = CGPoint(x: target.centerX, y: target.centerY)
                }
            }
            _ = try? dispatchMouseEvent(
                targetID: request.targetId,
                type: .mouseWheel,
                x: Double(point.x),
                y: Double(point.y),
                button: .none,
                clickCount: 0,
                deltaX: deltaX,
                deltaY: deltaY
            )

        case .navigate:
            if let rawURL = request.value?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawURL.isEmpty
            {
                _ = hostProvider?.navigateTarget(targetID: request.targetId, url: rawURL)
            }
        }
    }

    private func performDomElementOperationAsync(
        targetID: String,
        nodeID: UInt32,
        indexedRef: IndexedAxElementRef?,
        operation: String,
        value: String?,
        timeoutSeconds: TimeInterval
    ) async -> ResolvedDomTarget {
        // Path A: Resolve via exact Chromium `backendDOMNodeId` -> `DOM.resolveNode` + `Runtime.callFunctionOn`.
        if let backendNodeID = indexedRef?.backendDOMNodeId {
            if let resolveRecord = try? await dispatchCdp(
                targetID: targetID,
                method: "DOM.resolveNode",
                paramsJSON: Self.encodeJSON(["backendNodeId": backendNodeID]),
                timeoutSeconds: timeoutSeconds
            ),
               let resolveResp = resolveRecord.response,
               resolveResp.ok,
               let payload = resolveResp.payloadJSON,
               let objectID = Self.extractResolvedObjectID(fromCdpPayload: payload)
            {
                let argPayload: [String: Any] = [
                    "op": operation,
                    "value": value ?? "",
                ]
                let callParams: [String: Any] = [
                    "objectId": objectID,
                    "functionDeclaration": Self.domElementOperationFunctionJS,
                    "arguments": [["value": Self.encodeJSON(argPayload)]],
                    "returnByValue": true,
                ]
                if let callRecord = try? await dispatchCdp(
                    targetID: targetID,
                    method: "Runtime.callFunctionOn",
                    paramsJSON: Self.encodeJSON(callParams),
                    timeoutSeconds: timeoutSeconds
                ),
                   let callResp = callRecord.response,
                   callResp.ok,
                   let callPayload = callResp.payloadJSON,
                   let parsed = Self.parseDomOperationResult(fromCdpPayload: callPayload, objectID: objectID),
                   parsed.found
                {
                    return parsed
                }
            }
        }

        // Path B: Resolve via non-invasive `window.__prismNodeMap` with controlled role+name fallback.
        var evalPayload: [String: Any] = [
            "nodeId": Int(indexedRef?.domMapIndex ?? Int(nodeID)),
            "op": operation,
            "value": value ?? "",
        ]
        if let ref = indexedRef {
            evalPayload["role"] = ref.role
            evalPayload["name"] = ref.name
        }
        let safeArgJSON = Self.encodeJSON(evalPayload)
        let expression = "(\(Self.domLookupAndOperateJS))(\(safeArgJSON))"
        if let evalRecord = try? await dispatchCdp(
            targetID: targetID,
            method: "Runtime.evaluate",
            paramsJSON: Self.encodeJSON([
                "expression": expression,
                "returnByValue": true,
                "awaitPromise": false,
            ]),
            timeoutSeconds: timeoutSeconds
        ),
           let evalResp = evalRecord.response,
           evalResp.ok,
           let evalJSON = evalResp.payloadJSON,
           let parsed = Self.parseDomOperationResult(fromCdpPayload: evalJSON, objectID: nil)
        {
            return parsed
        }

        return ResolvedDomTarget(found: false, centerX: 0, centerY: 0, width: 0, height: 0, objectID: nil, handledDirectDom: false)
    }

    private static let domElementOperationFunctionJS: String = """
    function(argJson){
      try{
        var cfg=(typeof argJson==='string')?JSON.parse(argJson):(argJson||{});
        var el=this;
        if(!el||el.nodeType!==1){return JSON.stringify({found:false});}
        var op=String(cfg.op||'prepareClick');
        var val=String(cfg.value||'');
        if(typeof el.scrollIntoView==='function'){
          el.scrollIntoView({block:'center',inline:'center',behavior:'instant'});
        }
        var rect=el.getBoundingClientRect?el.getBoundingClientRect():{left:0,top:0,width:0,height:0};
        var cx=rect.left+(rect.width/2);
        var cy=rect.top+(rect.height/2);
        var handled=false;
        var tag=String(el.tagName||'').toLowerCase();
        if(op==='prepareClick'){
          if(rect.width<=0||rect.height<=0){
            if(typeof el.focus==='function'){el.focus();}
            if(typeof el.click==='function'){el.click();handled=true;}
          }
        }else if(op==='focusForType'||op==='focusOnly'){
          if(typeof el.focus==='function'){el.focus({preventScroll:true});}
          if(op==='focusForType'&&(tag==='input'||tag==='textarea')&&typeof el.setSelectionRange==='function'){
            try{var len=String(el.value||'').length;el.setSelectionRange(len,len);}catch(_){}
          }
        }else if(op==='fallbackSetValue'){
          if(typeof el.focus==='function'){el.focus({preventScroll:true});}
          if(tag==='input'||tag==='textarea'){
            var proto=(tag==='textarea')?window.HTMLTextAreaElement.prototype:window.HTMLInputElement.prototype;
            var desc=Object.getOwnPropertyDescriptor(proto,'value');
            var nextVal=String(el.value||'')+val;
            if(desc&&desc.set){desc.set.call(el,nextVal);}else{el.value=nextVal;}
            el.dispatchEvent(new Event('input',{bubbles:true}));
            el.dispatchEvent(new Event('change',{bubbles:true}));
            handled=true;
          }else if(el.isContentEditable){
            el.textContent=String(el.textContent||'')+val;
            el.dispatchEvent(new Event('input',{bubbles:true}));
            handled=true;
          }
        }else if(op==='selectOption'){
          if(tag==='select'&&el.options){
            var targetLower=val.trim().toLowerCase();
            var matchedIndex=-1;
            for(var i=0;i<el.options.length;i++){
              var opt=el.options[i];
              var ov=String(opt.value||'').trim();
              var ot=String(opt.textContent||opt.label||'').trim();
              if(ov===val||ot===val){matchedIndex=i;break;}
              if(matchedIndex<0&&(ov.toLowerCase()===targetLower||ot.toLowerCase()===targetLower)){matchedIndex=i;}
            }
            if(matchedIndex<0){
              for(var j=0;j<el.options.length;j++){
                var ot2=String(el.options[j].textContent||'').trim().toLowerCase();
                if(targetLower&&ot2.indexOf(targetLower)>=0){matchedIndex=j;break;}
              }
            }
            if(matchedIndex>=0){
              el.selectedIndex=matchedIndex;
              el.value=el.options[matchedIndex].value;
              el.dispatchEvent(new Event('input',{bubbles:true}));
              el.dispatchEvent(new Event('change',{bubbles:true}));
              handled=true;
            }
          }else{
            if(typeof el.click==='function'){el.click();}
            var opts=document.querySelectorAll('[role="option"],[role="menuitem"]');
            var lowerWant=val.trim().toLowerCase();
            for(var k=0;k<opts.length;k++){
              var candidate=opts[k];
              var txt=String(candidate.innerText||candidate.textContent||'').trim().toLowerCase();
              if(txt===lowerWant||(lowerWant&&txt.indexOf(lowerWant)>=0)){
                if(typeof candidate.click==='function'){candidate.click();handled=true;break;}
              }
            }
          }
        }
        return JSON.stringify({found:true,x:cx,y:cy,width:rect.width,height:rect.height,handled:handled});
      }catch(e){
        return JSON.stringify({found:false,error:String(e)});
      }
    }
    """

    private static var domLookupAndOperateJS: String {
        """
        function(cfg){
          try{
            var map=window.__prismNodeMap;
            var el=(map&&cfg.nodeId!=null)?map[cfg.nodeId]:null;
            if(el&&!el.isConnected){el=null;}
            if(!el&&cfg.name){
              var wantName=String(cfg.name).trim().toLowerCase();
              var wantRole=String(cfg.role||'').trim().toLowerCase();
              var pool=document.querySelectorAll('a,button,input,textarea,select,[role="button"],[role="link"],[role="combobox"],[role="textbox"],[role="tab"],[role="menuitem"],[contenteditable="true"]');
              for(var i=0;i<pool.length;i++){
                var cand=pool[i];
                if(cand.hidden||cand.getAttribute('aria-hidden')==='true'){continue;}
                var st=window.getComputedStyle?window.getComputedStyle(cand):null;
                if(st&&(st.display==='none'||st.visibility==='hidden')){continue;}
                var label=String(cand.getAttribute('aria-label')||cand.getAttribute('placeholder')||cand.innerText||cand.textContent||cand.getAttribute('title')||cand.getAttribute('name')||'').replace(/\\s+/g,' ').trim().toLowerCase();
                if(label!==wantName){continue;}
                if(wantRole){
                  var cTag=cand.tagName.toLowerCase();
                  var cRole=String(cand.getAttribute('role')||'').toLowerCase();
                  if(wantRole==='link'&&cTag!=='a'&&cRole!=='link'){continue;}
                  if(wantRole==='combobox'&&cTag!=='select'&&cRole!=='combobox'){continue;}
                  if((wantRole==='textbox'||wantRole==='searchbox')&&cTag!=='input'&&cTag!=='textarea'&&!cand.isContentEditable&&cRole!=='textbox'){continue;}
                }
                el=cand;
                break;
              }
            }
            if(!el){return JSON.stringify({found:false});}
            var operate=\(domElementOperationFunctionJS);
            return operate.call(el,cfg);
          }catch(e){
            return JSON.stringify({found:false,error:String(e)});
          }
        }
        """
    }

    private static func extractResolvedObjectID(fromCdpPayload payload: String) -> String? {
        guard let data = payload.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        if let object = root["object"] as? [String: Any],
           let objectID = object["objectId"] as? String,
           !objectID.isEmpty
        {
            return objectID
        }
        if let result = root["result"] as? [String: Any],
           let object = result["object"] as? [String: Any],
           let objectID = object["objectId"] as? String,
           !objectID.isEmpty
        {
            return objectID
        }
        return nil
    }

    private static func parseDomOperationResult(fromCdpPayload payload: String, objectID: String?) -> ResolvedDomTarget? {
        guard let raw = extractRuntimeEvaluateStringValue(fromCdpPayload: payload),
              let data = raw.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        let found = (dict["found"] as? Bool) ?? false
        let x = (dict["x"] as? NSNumber)?.doubleValue ?? 0
        let y = (dict["y"] as? NSNumber)?.doubleValue ?? 0
        let width = (dict["width"] as? NSNumber)?.doubleValue ?? 0
        let height = (dict["height"] as? NSNumber)?.doubleValue ?? 0
        let handled = (dict["handled"] as? Bool) ?? false
        return ResolvedDomTarget(
            found: found,
            centerX: x,
            centerY: y,
            width: width,
            height: height,
            objectID: objectID,
            handledDirectDom: handled
        )
    }

    private static func parseScrollDirective(_ rawValue: String?) -> (deltaX: Double, deltaY: Double, edge: String?) {
        let trimmed = (rawValue ?? "down").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed == "top" || trimmed == "bottom" {
            return (0, 0, trimmed)
        }
        let parts = trimmed.split(separator: ":", maxSplits: 1).map(String.init)
        let dir = parts.first ?? "down"
        let customMagnitude = parts.count > 1 ? Double(parts[1]) : nil
        let magnitude = max(40.0, min(customMagnitude ?? 240.0, 5000.0))
        switch dir {
        case "up":
            return (0, -magnitude, nil)
        case "left":
            return (-magnitude, 0, nil)
        case "right":
            return (magnitude, 0, nil)
        default:
            return (0, magnitude, nil)
        }
    }

    private func dispatchOptionalCdpInput(for request: ActionRequest, visualPoint: CGPoint?) {
        let point = visualPoint ?? CGPoint(x: 160, y: 120)
        switch request.action {
        case .click:
            _ = try? dispatchMouseEvent(
                targetID: request.targetId,
                type: .mousePressed,
                x: Double(point.x),
                y: Double(point.y),
                button: .left,
                clickCount: 1
            )
            _ = try? dispatchMouseEvent(
                targetID: request.targetId,
                type: .mouseReleased,
                x: Double(point.x),
                y: Double(point.y),
                button: .left,
                clickCount: 1
            )
        case .type:
            if let text = request.value {
                _ = try? insertText(targetID: request.targetId, text: text)
            }
        case .scroll:
            let (deltaX, deltaY, _) = Self.parseScrollDirective(request.value)
            _ = try? dispatchMouseEvent(
                targetID: request.targetId,
                type: .mouseWheel,
                x: Double(point.x),
                y: Double(point.y),
                button: .none,
                clickCount: 0,
                deltaX: deltaX,
                deltaY: deltaY
            )
        case .navigate:
            if let rawURL = request.value?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawURL.isEmpty
            {
                _ = hostProvider?.navigateTarget(targetID: request.targetId, url: rawURL)
            }
        case .pressKey:
            _ = try? dispatchKeyEvent(targetID: request.targetId, keySpec: request.value ?? "Enter")
        case .select:
            break
        }
    }

    private func buildMainTabReadResponse(
        snapshot: DualTargetHostSnapshot,
        rawContent: String,
        mode: ReadMode,
        deltaSinceRev: UInt64?,
        maxTokens: UInt32
    ) -> ReadPageResponse {
        let key = canonicalMainTabKey(for: snapshot.targetID)
        var revState = mainTabRevisions[key] ?? MainTabRevisionState(currentRev: 1, url: snapshot.url)
        if revState.url != snapshot.url {
            revState.url = snapshot.url
            revState.snapshotsByRev.removeAll()
        }

        let lines = Self.normalizedSnapshotLines(from: rawContent)

        let nextRev: UInt64
        let isDelta: Bool
        let outputContent: String

        if mode == .axTree {
            nextRev = max(revState.currentRev &+ 1, 1)
            if let baseRev = deltaSinceRev, let previousLines = revState.snapshotsByRev[baseRev] {
                outputContent = Self.computeDeltaContent(
                    previousLines: previousLines,
                    currentLines: lines,
                    baseRev: baseRev,
                    nextRev: nextRev
                )
                isDelta = true
            } else {
                outputContent = rawContent
                isDelta = false
            }

            revState.currentRev = nextRev
            revState.snapshotsByRev[nextRev] = lines
            if revState.snapshotsByRev.count > 32, let oldest = revState.snapshotsByRev.keys.min() {
                revState.snapshotsByRev.removeValue(forKey: oldest)
            }
        } else {
            nextRev = revState.currentRev
            isDelta = false
            outputContent = rawContent
        }

        revState.lastRenderedContent = outputContent
        mainTabRevisions[key] = revState

        let boundedContent = Self.truncateContent(outputContent, maxTokens: maxTokens)
        return ReadPageResponse(
            targetId: snapshot.targetID,
            axtreeRev: nextRev,
            content: boundedContent,
            estimatedTokens: Self.estimateTokens(for: boundedContent, fallback: 1),
            isDelta: isDelta
        )
    }

    private func recordObservedRevision(for targetID: String, rev: UInt64, url: String) {
        let key = canonicalMainTabKey(for: targetID)
        var revState = mainTabRevisions[key] ?? MainTabRevisionState(currentRev: rev, url: url)
        revState.currentRev = max(revState.currentRev, rev)
        if !url.isEmpty && revState.url != url {
            revState.url = url
            revState.snapshotsByRev.removeAll()
            revState.indexedElements.removeAll()
        }
        mainTabRevisions[key] = revState
    }

    private func canonicalMainTabKey(for targetID: String) -> String {
        if targetID == DualTargetConstants.activeTabTargetID,
           let active = hostProvider?.activeMainTabTarget
        {
            return active.targetID
        }
        return targetID
    }

    private func selectBestContent(
        cdpPayload: String?,
        fallbackMarkdown: String?,
        rustContent: String,
        mode: ReadMode
    ) -> String {
        if let cdpPayload, !cdpPayload.isEmpty {
            return cdpPayload
        }
        if mode == .reader, let fallbackMarkdown, !fallbackMarkdown.isEmpty {
            return fallbackMarkdown
        }
        return rustContent
    }

    private static func extractReadableContent(fromCdpPayload payload: String, mode: ReadMode) -> String? {
        extractReadableContentWithIndex(fromCdpPayload: payload, mode: mode)?.content
    }

    private static func extractReadableContentWithIndex(
        fromCdpPayload payload: String,
        mode: ReadMode
    ) -> (content: String, elements: [UInt32: IndexedAxElementRef])? {
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return (payload, [:])
        }

        if mode == .reader {
            if let markdown = object["markdown"] as? String, !markdown.isEmpty {
                return (markdown, [:])
            }
            if let text = object["text"] as? String, !text.isEmpty {
                return (text, [:])
            }
            if let strings = object["strings"] as? [String], !strings.isEmpty {
                let nonEmpty = strings.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                if !nonEmpty.isEmpty {
                    return (nonEmpty.joined(separator: "\n"), [:])
                }
            }
            return nil
        }

        if let nodes = object["nodes"] as? [[String: Any]], !nodes.isEmpty {
            var formatted: [String] = []
            formatted.reserveCapacity(min(nodes.count, 256))
            var indexed: [UInt32: IndexedAxElementRef] = [:]
            var seenLines = Set<String>()
            var seq = 1
            for node in nodes {
                if let ignored = node["ignored"] as? Bool, ignored {
                    continue
                }
                let role = (node["role"] as? [String: Any])?["value"] as? String
                    ?? (node["role"] as? String)
                    ?? "node"
                let lowerRole = role.lowercased()
                if lowerRole == "none"
                    || lowerRole == "ignored"
                    || lowerRole == "inlinetextbox"
                    || lowerRole == "linebreak"
                    || lowerRole == "genericcontainer"
                    || lowerRole == "generic"
                {
                    continue
                }
                let rawName = (node["name"] as? [String: Any])?["value"] as? String
                    ?? (node["name"] as? String)
                    ?? ""
                let name = rawName
                    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let rawVal = (node["value"] as? [String: Any])?["value"] as? String
                    ?? (node["value"] as? String)
                    ?? ""
                let value = rawVal.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty || !value.isEmpty else { continue }
                let dedupeKey = "\(lowerRole)|\(name)|\(value)"
                guard seenLines.insert(dedupeKey).inserted else { continue }
                let backendDOMNodeId = (node["backendDOMNodeId"] as? NSNumber)?.intValue
                let nodeID = UInt32(seq)
                indexed[nodeID] = IndexedAxElementRef(
                    nodeID: nodeID,
                    backendDOMNodeId: backendDOMNodeId,
                    domMapIndex: nil,
                    role: role,
                    name: name,
                    value: value.isEmpty ? nil : value
                )
                if !value.isEmpty && value != name {
                    formatted.append("[\(seq)] \(role) \"\(name)\" value=\"\(value)\"")
                } else {
                    formatted.append("[\(seq)] \(role) \"\(name)\"")
                }
                seq += 1
                if seq > 300 {
                    break
                }
            }
            if !formatted.isEmpty {
                return (formatted.joined(separator: "\n"), indexed)
            }
        }
        return (payload, [:])
    }

    private static func extractDomOutlineElementIndex(from outline: String) -> [UInt32: IndexedAxElementRef] {
        var result: [UInt32: IndexedAxElementRef] = [:]
        guard let regex = try? NSRegularExpression(pattern: #"^\[(\d+)\]\s+([A-Za-z0-9_\-]+)\s+"((?:\\.|[^"])*)""#) else {
            return result
        }
        for rawLine in outline.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            guard let match = regex.firstMatch(in: line, options: [], range: range),
                  let idRange = Range(match.range(at: 1), in: line),
                  let roleRange = Range(match.range(at: 2), in: line),
                  let nameRange = Range(match.range(at: 3), in: line),
                  let nodeID = UInt32(line[idRange])
            else {
                continue
            }
            let role = String(line[roleRange])
            let name = String(line[nameRange]).replacingOccurrences(of: "\\\"", with: "\"")
            result[nodeID] = IndexedAxElementRef(
                nodeID: nodeID,
                backendDOMNodeId: nil,
                domMapIndex: Int(nodeID),
                role: role,
                name: name,
                value: nil
            )
        }
        return result
    }

    private static func normalizedSnapshotLines(from text: String) -> [String] {
        text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private static func computeDeltaContent(
        previousLines: [String],
        currentLines: [String],
        baseRev: UInt64,
        nextRev: UInt64
    ) -> String {
        let previousSet = Set(previousLines)
        let currentSet = Set(currentLines)
        let added = currentLines.filter { !previousSet.contains($0) }.map { "+ \($0)" }
        let removed = previousLines.filter { !currentSet.contains($0) }.map { "- \($0)" }
        let diffLines = added + removed
        return diffLines.isEmpty
            ? "[DELTA rev \(baseRev)->\(nextRev)] no changes"
            : "[DELTA rev \(baseRev)->\(nextRev)]\n" + diffLines.joined(separator: "\n")
    }

    private static func truncateContent(_ text: String, maxTokens: UInt32) -> String {
        let maxChars = Int(max(maxTokens, 16)) * 4
        guard text.count > maxChars else { return text }
        return String(text.prefix(maxChars))
    }

    private static func estimateTokens(for text: String, fallback: UInt32) -> UInt32 {
        let count = text.utf8.count
        guard count > 0 else { return fallback }
        return UInt32(max(1, (count + 3) / 4))
    }

    /// Validates navigation destination URLs identically to Rust `validate_navigation_url`
    /// (`http://`, `https://`, or `about:blank` only; rejects `javascript:`, `file:`, `data:`,
    /// control characters, authority backslashes, and missing host).
    private static func validateNavigationURL(_ raw: String?) throws -> String {
        guard let raw else {
            throw PrismError.DslStaticCheckFailed(message: "Navigate action requires a destination URL")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F })
        else {
            throw PrismError.DslStaticCheckFailed(message: "Invalid navigation URL")
        }
        if trimmed.lowercased() == "about:blank" {
            return "about:blank"
        }
        guard let schemeRange = trimmed.range(of: "://") else {
            throw PrismError.DslStaticCheckFailed(message: "Navigation URL must specify http:// or https://")
        }
        let scheme = trimmed[..<schemeRange.lowerBound].lowercased()
        guard scheme == "http" || scheme == "https" else {
            throw PrismError.DslStaticCheckFailed(message: "Disallowed navigation URL scheme: \(scheme)")
        }
        let afterScheme = trimmed[schemeRange.upperBound...]
        let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        let authority = afterScheme[..<authorityEnd]
        guard !authority.isEmpty, !authority.contains("\\") else {
            throw PrismError.DslStaticCheckFailed(message: "Malformed navigation authority")
        }
        guard let components = URLComponents(string: trimmed),
              let host = components.host,
              !host.isEmpty
        else {
            throw PrismError.DslStaticCheckFailed(message: "Navigation URL has no valid host")
        }
        return trimmed
    }

    /// Extracts decoded path and optional query from a validated navigation URL so
    /// `RedActionSurfaceGuard` catches high-risk payment/deletion routes (e.g. `/checkout`,
    /// `/confirm-payment`, `/delete-account`, `/wire-funds`) identically to Rust `prism-guard`.
    private static func navigationRiskLabel(for validatedURL: String) -> String? {
        guard let components = URLComponents(string: validatedURL) else {
            return nil
        }
        let path = components.path
        let query = components.query ?? ""
        if !path.isEmpty && !query.isEmpty {
            return "\(path)?\(query)"
        }
        if !path.isEmpty {
            return path
        }
        return query.isEmpty ? nil : query
    }

    private static func readLiveHostURL(_ handle: OpaquePointer) -> String? {
        guard !prism_cef_host_is_torn_down(handle) else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(PRISM_CEF_MAX_URL_LEN))
        let count = prism_cef_host_copy_current_url(handle, &buffer, buffer.count)
        guard count > 0 else { return nil }
        return buffer.withUnsafeBufferPointer { ptr in
            String(cString: ptr.baseAddress!)
        }
    }

    private enum LiveDslStep {
        case useTarget(String)
        case read(ReadMode)
        case act(kind: ActionKind, nodeID: UInt32?, value: String?)
        case waitMs(UInt64)
    }

    private func forwardExecutedDslNavigationsToLiveHost(from source: String) {
        guard let steps = try? Self.parseVerifiedDslSteps(from: source) else { return }
        var currentTarget = DualTargetConstants.activeTabTargetID
        for step in steps {
            switch step {
            case .useTarget(let target):
                currentTarget = target
            case .act(let kind, _, let value) where kind == .navigate:
                guard let rawURL = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawURL.isEmpty
                else { continue }
                if rawURL.lowercased() != "about:blank", isZeroAiBlocked(url: rawURL) {
                    continue
                }
                if currentTarget == DualTargetConstants.sidePanelTargetID,
                   let sp = hostProvider?.sidePanelTarget,
                   !sp.aiReadEnabled
                {
                    continue
                }
                if hostProvider?.navigateTarget(targetID: currentTarget, url: rawURL) == true {
                    notifyAiTargetActivity(targetID: currentTarget, source: "AI (DSL)")
                }
            default:
                break
            }
        }
    }

    private func executeStaticallyVerifiedLiveDsl(
        source: String,
        maxSteps: UInt8
    ) throws -> [ActionResult] {
        let steps = try Self.parseVerifiedDslSteps(from: source)
        let policyCeiling = Int(coreService.getSecurityPolicy().maxAgentSteps)
        let effectiveMaxSteps = max(1, min(Int(maxSteps), policyCeiling))

        var currentTarget = DualTargetConstants.activeTabTargetID
        var currentRev: UInt64?
        var results: [ActionResult] = []
        var executedStepCount = 0

        for step in steps {
            switch step {
            case .useTarget(let targetRef):
                guard let snapshot = resolveTargetSnapshot(for: targetRef) else {
                    throw PrismError.TargetNotFound(message: "Live target \(targetRef) not found")
                }
                currentTarget = (targetRef == DualTargetConstants.sidePanelTargetID)
                    ? DualTargetConstants.sidePanelTargetID
                    : snapshot.targetID
                currentRev = latestAxTreeRev(for: currentTarget) ?? 1

            case .read(let mode):
                executedStepCount += 1
                if executedStepCount > effectiveMaxSteps {
                    throw PrismError.StepBudgetExceeded(message: "DSL step budget exceeded (\(effectiveMaxSteps))")
                }
                let response = try readPage(
                    targetID: currentTarget,
                    mode: mode,
                    deltaSinceRev: nil,
                    maxTokens: 2048
                )
                currentRev = response.axtreeRev

            case .act(let kind, let nodeID, let value):
                executedStepCount += 1
                if executedStepCount > effectiveMaxSteps {
                    throw PrismError.StepBudgetExceeded(message: "DSL step budget exceeded (\(effectiveMaxSteps))")
                }
                guard let snapshot = resolveTargetSnapshot(for: currentTarget) else {
                    throw PrismError.TargetNotFound(message: "Live target \(currentTarget) not found")
                }
                let resolvedTargetID = (currentTarget == DualTargetConstants.sidePanelTargetID)
                    ? DualTargetConstants.sidePanelTargetID
                    : snapshot.targetID
                let rev = currentRev ?? latestAxTreeRev(for: resolvedTargetID) ?? 1
                let result = try executeAction(
                    ActionRequest(
                        targetId: resolvedTargetID,
                        axtreeRev: rev,
                        action: kind,
                        nodeId: nodeID,
                        value: value,
                        sourceOrigin: nil
                    )
                )
                currentRev = result.newAxtreeRev
                results.append(result)

            case .waitMs(let durationMs):
                executedStepCount += 1
                if executedStepCount > effectiveMaxSteps {
                    throw PrismError.StepBudgetExceeded(message: "DSL step budget exceeded (\(effectiveMaxSteps))")
                }
                // Keep MainActor responsive while honoring short pacing waits.
                let boundedMs = min(durationMs, 50)
                if boundedMs > 0 {
                    Thread.sleep(forTimeInterval: Double(boundedMs) / 1000.0)
                }
            }
        }

        return results
    }

    private func executeStaticallyVerifiedLiveDslAsync(
        source: String,
        maxSteps: UInt8,
        timeoutSeconds: TimeInterval
    ) async throws -> [ActionResult] {
        let steps = try Self.parseVerifiedDslSteps(from: source)
        let policyCeiling = Int(coreService.getSecurityPolicy().maxAgentSteps)
        let effectiveMaxSteps = max(1, min(Int(maxSteps), policyCeiling))

        var currentTarget = DualTargetConstants.activeTabTargetID
        var currentRev: UInt64?
        var results: [ActionResult] = []
        var executedStepCount = 0

        for step in steps {
            switch step {
            case .useTarget(let targetRef):
                guard let snapshot = resolveTargetSnapshot(for: targetRef) else {
                    throw PrismError.TargetNotFound(message: "Live target \(targetRef) not found")
                }
                currentTarget = (targetRef == DualTargetConstants.sidePanelTargetID)
                    ? DualTargetConstants.sidePanelTargetID
                    : snapshot.targetID
                currentRev = latestAxTreeRev(for: currentTarget) ?? 1

            case .read(let mode):
                executedStepCount += 1
                if executedStepCount > effectiveMaxSteps {
                    throw PrismError.StepBudgetExceeded(message: "DSL step budget exceeded (\(effectiveMaxSteps))")
                }
                let response = try await readPageAsync(
                    targetID: currentTarget,
                    mode: mode,
                    deltaSinceRev: nil,
                    maxTokens: 2048,
                    timeoutSeconds: timeoutSeconds
                )
                currentRev = response.axtreeRev

            case .act(let kind, let nodeID, let value):
                executedStepCount += 1
                if executedStepCount > effectiveMaxSteps {
                    throw PrismError.StepBudgetExceeded(message: "DSL step budget exceeded (\(effectiveMaxSteps))")
                }
                guard let snapshot = resolveTargetSnapshot(for: currentTarget) else {
                    throw PrismError.TargetNotFound(message: "Live target \(currentTarget) not found")
                }
                let resolvedTargetID = (currentTarget == DualTargetConstants.sidePanelTargetID)
                    ? DualTargetConstants.sidePanelTargetID
                    : snapshot.targetID
                let rev = currentRev ?? latestAxTreeRev(for: resolvedTargetID) ?? 1
                let result = try await executeActionAsync(
                    ActionRequest(
                        targetId: resolvedTargetID,
                        axtreeRev: rev,
                        action: kind,
                        nodeId: nodeID,
                        value: value,
                        sourceOrigin: nil
                    ),
                    timeoutSeconds: timeoutSeconds
                )
                currentRev = result.newAxtreeRev
                results.append(result)

            case .waitMs(let durationMs):
                executedStepCount += 1
                if executedStepCount > effectiveMaxSteps {
                    throw PrismError.StepBudgetExceeded(message: "DSL step budget exceeded (\(effectiveMaxSteps))")
                }
                let boundedMs = min(durationMs, 100)
                if boundedMs > 0 {
                    try? await Task.sleep(nanoseconds: boundedMs * 1_000_000)
                }
            }
        }

        return results
    }

    private static func parseVerifiedDslSteps(from source: String) throws -> [LiveDslStep] {
        // Strip EBNF `(* ... *)` and `// ...` comments ONLY outside double-quoted strings
        // so URLs like `https://example.com` are never truncated at `//`.
        var cleaned = stripCommentsOutsideQuotes(source)

        // Remove leading `policy { ... }` header block.
        if let policyRegex = try? NSRegularExpression(pattern: #"\bpolicy\s*\{[\s\S]*?\}"#, options: [.caseInsensitive]) {
            let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
            if let match = policyRegex.firstMatch(in: cleaned, options: [], range: range),
               let swiftRange = Range(match.range, in: cleaned)
            {
                cleaned.removeSubrange(swiftRange)
            }
        }

        // Expand bounded `repeat N { ... }` blocks (1..=5 already verified by Rust `prism-dsl`).
        if let repeatRegex = try? NSRegularExpression(pattern: #"\brepeat\s+(\d+)\s*\{([^{}]*)\}"#, options: [.caseInsensitive]) {
            var guardIterations = 0
            while guardIterations < 32 {
                guardIterations += 1
                let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
                guard let match = repeatRegex.firstMatch(in: cleaned, options: [], range: range),
                      let fullRange = Range(match.range, in: cleaned),
                      let countRange = Range(match.range(at: 1), in: cleaned),
                      let bodyRange = Range(match.range(at: 2), in: cleaned),
                      let repeatCount = Int(cleaned[countRange]),
                      (1...5).contains(repeatCount)
                else {
                    break
                }
                let body = String(cleaned[bodyRange])
                let expanded = Array(repeating: body, count: repeatCount).joined(separator: "\n")
                cleaned.replaceSubrange(fullRange, with: expanded)
            }
        }

        var steps: [LiveDslStep] = []
        for rawStmt in splitStatementsOutsideQuotes(cleaned) {
            let stmt = rawStmt.trimmingCharacters(in: .whitespacesAndNewlines)
            if stmt.isEmpty { continue }

            if let match = firstMatch(#"^use\s+(?:(@active_tab|@sidepanel)|"([^"\r\n]+)")$"#, in: stmt) {
                let target = match[1].isEmpty ? match[2] : match[1].lowercased()
                steps.append(.useTarget(target))
            } else if let match = firstMatch(#"^read\s+(reader|axtree)$"#, in: stmt) {
                steps.append(.read(match[1].lowercased() == "reader" ? .reader : .axTree))
            } else if let match = firstMatch(#"^navigate\s+"([^"\r\n]+)"$"#, in: stmt) {
                steps.append(.act(kind: .navigate, nodeID: nil, value: match[1]))
            } else if let match = firstMatch(#"^click\s+#(\d+)$"#, in: stmt), let nodeID = UInt32(match[1]) {
                steps.append(.act(kind: .click, nodeID: nodeID, value: nil))
            } else if let match = firstMatch(#"^type\s+#(\d+)\s+"([^"\r\n]*)"$"#, in: stmt), let nodeID = UInt32(match[1]) {
                steps.append(.act(kind: .type, nodeID: nodeID, value: match[2]))
            } else if let match = firstMatch(#"^select\s+#(\d+)\s+"([^"\r\n]*)"$"#, in: stmt), let nodeID = UInt32(match[1]) {
                steps.append(.act(kind: .select, nodeID: nodeID, value: match[2]))
            } else if let match = firstMatch(#"^scroll\s+(up|down)\s+(\d+)$"#, in: stmt) {
                steps.append(.act(kind: .scroll, nodeID: nil, value: "\(match[1].lowercased()):\(match[2])"))
            } else if let match = firstMatch(#"^press\s+"([^"\r\n]+)"$"#, in: stmt) {
                steps.append(.act(kind: .pressKey, nodeID: nil, value: match[1]))
            } else if let match = firstMatch(#"^wait\s+(\d+)\s*ms$"#, in: stmt), let ms = UInt64(match[1]) {
                steps.append(.waitMs(ms))
            } else {
                throw PrismError.DslStaticCheckFailed(message: "Unsupported DSL statement in live executor: \(stmt)")
            }
        }
        return steps
    }

    private static func stripCommentsOutsideQuotes(_ input: String) -> String {
        let chars = Array(input)
        var out = String()
        out.reserveCapacity(chars.count)
        var i = 0
        var inQuotes = false
        while i < chars.count {
            let ch = chars[i]
            if inQuotes {
                out.append(ch)
                if ch == "\"" {
                    inQuotes = false
                }
                i += 1
                continue
            }
            if ch == "\"" {
                inQuotes = true
                out.append(ch)
                i += 1
            } else if ch == "(" && i + 1 < chars.count && chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == ")") {
                    i += 1
                }
                i = min(i + 2, chars.count)
                out.append(" ")
            } else if ch == "/" && i + 1 < chars.count && chars[i + 1] == "/" {
                i += 2
                while i < chars.count && chars[i] != "\n" && chars[i] != "\r" {
                    i += 1
                }
                out.append(" ")
            } else {
                out.append(ch)
                i += 1
            }
        }
        return out
    }

    private static func splitStatementsOutsideQuotes(_ input: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false
        for ch in input {
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
            } else if ch == ";" && !inQuotes {
                result.append(current)
                current.removeAll(keepingCapacity: true)
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    private static func firstMatch(_ pattern: String, in input: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        guard let match = regex.firstMatch(in: input, options: [], range: range) else {
            return nil
        }
        var groups: [String] = []
        for idx in 0..<match.numberOfRanges {
            let r = match.range(at: idx)
            if r.location != NSNotFound, let swiftRange = Range(r, in: input) {
                groups.append(String(input[swiftRange]))
            } else {
                groups.append("")
            }
        }
        return groups
    }

    private static func encodeJSON(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return string
    }
}
