import Darwin
import Foundation
import os
import PrismCoreBindings
import PrismCoreService

/// Structured DOM / browser-surface metadata passed from native CEF / Agent layers before
/// dispatching an interactive action.
///
/// Used by `RedActionSurfaceGuard` for defense-in-depth confirmation when rich DOM metadata
/// (`elementLabel`, `inputType`, `httpMethod`, `sourcePane`, `targetPane`) is present alongside
/// Rust `PrismCoreService`'s UniFFI security gates.
public struct SurfaceActionDescriptor: Sendable, Equatable {
    public let targetId: String
    public let targetUrl: String
    public let targetPane: TargetKind
    public let action: ActionKind
    public let elementLabel: String?
    public let inputType: String?
    public let httpMethod: String?
    public let sourceOrigin: String?
    public let sourcePane: TargetKind?
    public let value: String?

    public init(
        targetId: String,
        targetUrl: String,
        targetPane: TargetKind,
        action: ActionKind,
        elementLabel: String? = nil,
        inputType: String? = nil,
        httpMethod: String? = nil,
        sourceOrigin: String? = nil,
        sourcePane: TargetKind? = nil,
        value: String? = nil
    ) {
        self.targetId = targetId
        self.targetUrl = targetUrl
        self.targetPane = targetPane
        self.action = action
        self.elementLabel = elementLabel
        self.inputType = inputType
        self.httpMethod = httpMethod
        self.sourceOrigin = sourceOrigin
        self.sourcePane = sourcePane
        self.value = value
    }
}

/// Defense-in-depth Swift surface guard aligned with `contracts/security/zero_ai_domains.toml`
/// and `crates/prism-guard`.
///
/// - Evaluates DOM metadata (`inputType`, `httpMethod`, obfuscated/localized `elementLabel`,
///   and cross-pane `MainTab <-> @sidepanel` taint) against live Rust `SecurityPolicyConfig`
///   queried from `PrismCoreService.getSecurityPolicy()`.
/// - Whenever Red-tier human confirmation is required, routes directly through the unforgeable
///   native AppKit `RedActionConfirmationPresenting` (`NSPanel`).
/// - Strictly fail-closed: rejection throws `PrismError.TaintCrossOrigin` or
///   `PrismError.UserRejectedRedAction` without executing the action.
public final class RedActionSurfaceGuard: Sendable {
    // Contract-aligned constants from `contracts/security/zero_ai_domains.toml`.
    private static let sensitiveInputTypes: Set<String> = [
        "password",
        "cc-number",
        "cc-csc",
        "cc-exp",
    ]

    private static let blockedHttpMethods: Set<String> = [
        "POST",
        "PUT",
        "DELETE",
        "PATCH",
    ]

    private static let criticalAsciiKeywords: Set<String> = [
        "pay", "payment", "checkout", "place order", "purchase",
        "buy now", "confirm payment", "delete", "remove account",
        "transfer", "wire",
    ]

    private static let allAsciiKeywords: [String] = [
        "pay", "checkout", "place order", "purchase", "buy now",
        "confirm payment", "delete", "remove account", "transfer",
        "wire", "submit", "authorize",
    ]

    private static let criticalCjkKeywords: [String] = [
        "付款", "結帳", "確認付款", "立即購買", "下單", "轉帳", "刪除", "移除帳號",
    ]

    private static let allCjkKeywords: [String] = [
        "付款", "結帳", "確認付款", "立即購買", "下單", "轉帳", "刪除", "移除帳號", "送出",
    ]

    private let coreService: PrismCoreService
    private let presenter: any RedActionConfirmationPresenting
    private let promptCounter = OSAllocatedUnfairLock(initialState: UInt64(0))
    private static let auditWriteLock = OSAllocatedUnfairLock(initialState: ())

    public init(
        coreService: PrismCoreService,
        presenter: any RedActionConfirmationPresenting
    ) {
        self.coreService = coreService
        self.presenter = presenter
    }

    /// Evaluates rich DOM surface metadata against the live Rust `PrismCoreService` policy and
    /// invokes the unforgeable native `NSPanel` presenter whenever Red-tier confirmation applies.
    ///
    /// - Returns: The evaluated `RiskTier` when permitted to proceed.
    /// - Throws: `PrismError.TaintCrossOrigin` or `PrismError.UserRejectedRedAction` on denial.
    public func authorizeSurfaceAction(_ descriptor: SurfaceActionDescriptor) throws -> RiskTier {
        let policy = coreService.getSecurityPolicy()

        var tier: RiskTier = (descriptor.action == .scroll) ? .green : .yellow
        var isCriticalRed = false
        var isCrossOriginTaint = false
        var resolvedSourceOrigin = descriptor.sourceOrigin

        // 1. Sensitive input types (`password`, `cc-number`, `cc-csc`, `cc-exp`)
        if let rawInputType = descriptor.inputType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           Self.sensitiveInputTypes.contains(rawInputType) {
            tier = .red
            isCriticalRed = true
        }

        // 2. Blocked mutating HTTP methods (`POST`, `PUT`, `DELETE`, `PATCH`)
        if let rawMethod = descriptor.httpMethod?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
           Self.blockedHttpMethods.contains(rawMethod) {
            tier = .red
            if rawMethod == "DELETE" {
                isCriticalRed = true
            }
        }

        // 3. High-risk English & Traditional Chinese button/element keywords (anti-obfuscation)
        if descriptor.action != .scroll, let label = descriptor.elementLabel {
            let match = Self.matchHighRiskKeywords(in: label)
            if match.matched {
                tier = .red
                if match.isCritical {
                    isCriticalRed = true
                }
            }
        }

        // 4. Cross-origin / Cross-pane (`MainTab <-> @sidepanel`) Taint Tracking
        if policy.crossPaneTaintTrackingEnabled && descriptor.action != .scroll {
            let targetOrigin = Self.canonicalOrigin(for: descriptor.targetUrl)
            var crossPane = false
            var crossOrigin = false

            if let sourcePane = descriptor.sourcePane, sourcePane != descriptor.targetPane {
                crossPane = true
                if resolvedSourceOrigin == nil {
                    resolvedSourceOrigin = (sourcePane == .sidePanel) ? "@sidepanel" : "@main_tab"
                }
            }

            if let rawSrc = descriptor.sourceOrigin?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawSrc.isEmpty {
                let lowered = rawSrc.lowercased()
                if lowered == "@sidepanel" || lowered == "sidepanel" {
                    resolvedSourceOrigin = "@sidepanel"
                    if descriptor.targetPane != .sidePanel {
                        crossPane = true
                    }
                } else if lowered == "@main_tab" || lowered == "@active_tab" || lowered == "main_tab" {
                    resolvedSourceOrigin = "@main_tab"
                    if descriptor.targetPane != .mainTab {
                        crossPane = true
                    }
                } else {
                    let normSrc = Self.canonicalOrigin(for: rawSrc)
                    resolvedSourceOrigin = normSrc
                    if normSrc != targetOrigin {
                        crossOrigin = true
                    }
                }
            }

            if crossPane || crossOrigin {
                isCrossOriginTaint = true
                tier = .red
            }
        }

        guard tier == .red else {
            return tier
        }

        let requiresPrompt: Bool
        switch policy.redActionPolicy {
        case .strict:
            requiresPrompt = true
        case .criticalOnly:
            requiresPrompt = isCriticalRed || isCrossOriginTaint
        case .expertAutoApprove:
            requiresPrompt = false
        }

        let domain = Self.extractDomain(from: descriptor.targetUrl)
        let methodSuffix = descriptor.httpMethod.map { " [\($0.uppercased())]" } ?? ""
        let inputSuffix = descriptor.inputType.map { " [input:\($0.lowercased())]" } ?? ""
        // SECURITY INVARIANT: Never include raw `descriptor.value` (passwords/cards/tokens)
        // in `actionSummary` or persisted audit logs.
        let safeSummary = "\(descriptor.action) on \(descriptor.targetUrl)\(methodSuffix)\(inputSuffix)"

        if requiresPrompt {
            let seq = promptCounter.withLock { value -> UInt64 in
                value &+= 1
                return value
            }
            let prompt = RedActionPrompt(
                promptId: "surface-red-\(seq)",
                targetDomain: domain,
                actionSummary: safeSummary,
                elementLabel: descriptor.elementLabel,
                sourceOrigin: resolvedSourceOrigin,
                isCrossOriginTaint: isCrossOriginTaint
            )
            let approved = presenter.presentConfirmation(for: prompt)
            if !approved {
                if isCrossOriginTaint {
                    throw PrismError.TaintCrossOrigin(
                        message: "Cross-origin or cross-pane taint rejected by native NSPanel"
                    )
                }
                throw PrismError.UserRejectedRedAction(
                    message: "Red-tier surface action rejected by native NSPanel"
                )
            }
        } else if policy.redActionPolicy == .expertAutoApprove {
            // HARD INVARIANT (AGENTS.md §3.2 #3): Every Expert Mode auto-approved Red action
            // MUST be persisted to the local append-only Audit Log (`security_audit.jsonl`).
            // Fail-closed if disk persistence fails.
            try appendExpertAutoApproveAuditEntry(
                targetDomain: domain,
                actionSummary: safeSummary,
                isCrossOriginTaint: isCrossOriginTaint
            )
        }

        return .red
    }

    // MARK: - Append-Only Local Security Audit Log (AGENTS.md §3.2 #3)

    /// Appends a sanitized JSONL security audit record to `<dataDirectoryPath>/security_audit.jsonl`
    /// with `O_APPEND` and `0600` permissions (never records raw passwords, card numbers, or tokens).
    public static func appendAuditEntry(
        dataDirectoryPath: String,
        eventType: String = "expert_auto_approved",
        source: String = "surface_guard",
        targetDomain: String,
        actionSummary: String,
        tier: String = "Red",
        decision: String = "expert_auto_approved",
        policyMode: String = "ExpertAutoApprove",
        isCrossOriginTaint: Bool
    ) throws {
        let trimmedDir = dataDirectoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDir.isEmpty && trimmedDir != ":memory:" else {
            return
        }

        let now = Date()
        let unixMs = UInt64(max(0.0, now.timeIntervalSince1970 * 1000.0))
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let timestamp = formatter.string(from: now)

        let payload: [String: Any] = [
            "timestamp": timestamp,
            "timestamp_unix_ms": unixMs,
            "event_type": eventType,
            "source": source,
            "target_domain": targetDomain,
            "action_summary": actionSummary,
            "tier": tier,
            "decision": decision,
            "policy_mode": policyMode,
            "is_cross_origin_taint": isCrossOriginTaint,
        ]

        guard JSONSerialization.isValidJSONObject(payload),
              var mutableLineData = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        else {
            throw PrismError.InternalError(
                message: "Failed to serialize ExpertAutoApprove surface audit entry"
            )
        }
        mutableLineData.append(0x0A) // '\n'
        let lineData = mutableLineData

        let dirURL = URL(fileURLWithPath: trimmedDir, isDirectory: true)
        let auditFilePath = dirURL.appendingPathComponent("security_audit.jsonl").path

        try Self.auditWriteLock.withLock {
            let fm = FileManager.default
            if !fm.fileExists(atPath: dirURL.path) {
                do {
                    try fm.createDirectory(
                        at: dirURL,
                        withIntermediateDirectories: true,
                        attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
                    )
                } catch {
                    throw PrismError.InternalError(
                        message: "Failed to create audit log directory: \(error.localizedDescription)"
                    )
                }
            }

            let fd = Darwin.open(
                auditFilePath,
                O_WRONLY | O_CREAT | O_APPEND,
                mode_t(S_IRUSR | S_IWUSR)
            )
            guard fd >= 0 else {
                let errNo = errno
                throw PrismError.InternalError(
                    message: "Failed to open append-only security audit log (errno=\(errNo))"
                )
            }
            defer { _ = Darwin.close(fd) }

            try lineData.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                var bytesWritten = 0
                let totalBytes = rawBuffer.count
                while bytesWritten < totalBytes {
                    let n = Darwin.write(
                        fd,
                        baseAddress.advanced(by: bytesWritten),
                        totalBytes - bytesWritten
                    )
                    if n < 0 {
                        if errno == EINTR { continue }
                        let errNo = errno
                        throw PrismError.InternalError(
                            message: "Failed to append security audit log entry (errno=\(errNo))"
                        )
                    }
                    bytesWritten += n
                }
            }
        }
    }

    private func appendExpertAutoApproveAuditEntry(
        targetDomain: String,
        actionSummary: String,
        isCrossOriginTaint: Bool
    ) throws {
        try Self.appendAuditEntry(
            dataDirectoryPath: coreService.dataDirectoryPath,
            eventType: "expert_auto_approved",
            source: "surface_guard",
            targetDomain: targetDomain,
            actionSummary: actionSummary,
            tier: "Red",
            decision: "expert_auto_approved",
            policyMode: "ExpertAutoApprove",
            isCrossOriginTaint: isCrossOriginTaint
        )
    }

    // MARK: - Anti-Obfuscation Helpers (aligned 1:1 with `crates/prism-guard/src/guard.rs`)

    /// Strips invisible/zero-width Unicode characters and normalizes fullwidth ASCII characters
    /// to defeat keyword obfuscation bypasses.
    public static func sanitizeObfuscation(_ text: String) -> String {
        var result = String()
        result.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v == 0x00AD
                || v == 0x034F
                || v == 0x061C
                || v == 0x180E
                || (0x200B...0x200F).contains(v)
                || (0x202A...0x202E).contains(v)
                || (0x2060...0x206F).contains(v)
                || v == 0xFEFF
            {
                continue
            }
            if v == 0x3000 {
                result.append(" ")
            } else if (0xFF01...0xFF5E).contains(v), let ascii = UnicodeScalar(v - 0xFEE0) {
                result.append(Character(ascii))
            } else {
                result.append(Character(scalar))
            }
        }
        return result
    }

    private static func matchHighRiskKeywords(in rawText: String) -> (matched: Bool, isCritical: Bool) {
        let sanitized = sanitizeObfuscation(rawText)
        let lowered = sanitized.lowercased()
        let plainTokens = tokenizeAsciiPlain(sanitized)
        let camelTokens = tokenizeAsciiCamel(sanitized)

        var matched = false
        var isCritical = false

        for cjk in allCjkKeywords where lowered.contains(cjk) {
            matched = true
            if criticalCjkKeywords.contains(cjk) {
                isCritical = true
            }
        }

        for keyword in allAsciiKeywords {
            let kwTokens = tokenizeAsciiPlain(keyword)
            if matchesPhrase(tokens: plainTokens, phrase: kwTokens)
                || matchesPhrase(tokens: camelTokens, phrase: kwTokens)
            {
                matched = true
                if criticalAsciiKeywords.contains(keyword) {
                    isCritical = true
                }
            }
        }

        return (matched, isCritical)
    }

    private static func tokenizeAsciiPlain(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for scalar in text.unicodeScalars {
            if (0x30...0x39).contains(scalar.value)
                || (0x41...0x5A).contains(scalar.value)
                || (0x61...0x7A).contains(scalar.value)
            {
                current.append(Character(scalar).lowercased())
            } else if !current.isEmpty {
                tokens.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func tokenizeAsciiCamel(_ text: String) -> [String] {
        enum ScalarKind { case upper, lower, digit }
        var tokens: [String] = []
        var current = ""
        var prevKind: ScalarKind?

        for scalar in text.unicodeScalars {
            let v = scalar.value
            let kind: ScalarKind
            if (0x41...0x5A).contains(v) {
                kind = .upper
            } else if (0x61...0x7A).contains(v) {
                kind = .lower
            } else if (0x30...0x39).contains(v) {
                kind = .digit
            } else {
                if !current.isEmpty {
                    tokens.append(current)
                    current.removeAll(keepingCapacity: true)
                }
                prevKind = nil
                continue
            }

            let shouldSplit: Bool
            switch (prevKind, kind) {
            case (.lower, .upper), (.digit, .upper), (.digit, .lower), (.upper, .digit), (.lower, .digit):
                shouldSplit = true
            default:
                shouldSplit = false
            }

            if shouldSplit && !current.isEmpty {
                tokens.append(current)
                current.removeAll(keepingCapacity: true)
            }
            current.append(Character(scalar).lowercased())
            prevKind = kind
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func matchesPhrase(tokens: [String], phrase: [String]) -> Bool {
        guard !phrase.isEmpty, tokens.count >= phrase.count else {
            return false
        }
        if phrase.count == 1 {
            return tokens.contains { asciiTokenMatches($0, keyword: phrase[0]) }
        }
        let n = phrase.count
        for start in 0...(tokens.count - n) {
            var ok = true
            for offset in 0..<n {
                let tok = tokens[start + offset]
                let kw = phrase[offset]
                if offset + 1 == n {
                    if !asciiTokenMatches(tok, keyword: kw) {
                        ok = false
                        break
                    }
                } else if tok != kw {
                    ok = false
                    break
                }
            }
            if ok {
                return true
            }
        }
        return false
    }

    private static func asciiTokenMatches(_ token: String, keyword: String) -> Bool {
        if token == keyword {
            return true
        }
        if token.hasPrefix(keyword) {
            let suffix = String(token.dropFirst(keyword.count))
            return [
                "s", "es", "d", "ed", "ing", "ment", "ments",
                "red", "ring", "ted", "ting", "tion", "tions",
            ].contains(suffix)
        }
        if keyword.hasSuffix("e") {
            let stem = String(keyword.dropLast())
            if token.hasPrefix(stem) {
                let suffix = String(token.dropFirst(stem.count))
                return ["ing", "ed", "er", "ers", "ation", "ations"].contains(suffix)
            }
        }
        return false
    }

    private static func extractDomain(from rawUrl: String) -> String {
        guard let url = URL(string: rawUrl), let host = url.host, !host.isEmpty else {
            return rawUrl
        }
        return host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    private static func canonicalOrigin(for rawUrl: String) -> String {
        let trimmed = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
              !host.isEmpty
        else {
            return "opaque:\(trimmed.lowercased())"
        }
        if let port = url.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }
}
