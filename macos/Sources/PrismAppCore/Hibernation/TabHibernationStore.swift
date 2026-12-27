import Darwin
import Foundation
import os

/// Persistent non-sensitive hibernation snapshot captured before physically tearing down a tab's CEF host.
///
/// Security invariant:
/// `nonSensitiveFormJson` is ALWAYS passed through `HibernationFormSanitizer.sanitize(_:)` before
/// construction and again before disk persistence, guaranteeing passwords, credit card numbers (including
/// Luhn-valid numbers under generic field names), CVV/CSC, expiration dates, tokens, secrets, and API keys
/// can never be written to disk.
public struct HibernatedTabRecord: Codable, Equatable, Sendable {
    public let tabId: UUID
    public let url: String
    public let title: String
    public let scrollX: Double
    public let scrollY: Double
    public let nonSensitiveFormJson: String
    public let thumbnailPngData: Data?
    public let hibernatedAt: Date

    public init(
        tabId: UUID,
        url: String,
        title: String,
        scrollX: Double,
        scrollY: Double,
        nonSensitiveFormJson: String,
        thumbnailPngData: Data?,
        hibernatedAt: Date
    ) {
        self.tabId = tabId
        self.url = url
        self.title = title
        self.scrollX = scrollX
        self.scrollY = scrollY
        self.nonSensitiveFormJson = HibernationFormSanitizer.sanitize(nonSensitiveFormJson)
        self.thumbnailPngData = thumbnailPngData
        self.hibernatedAt = hibernatedAt
    }

    /// Returns a copy whose `nonSensitiveFormJson` is freshly re-sanitized.
    public func sanitized() -> HibernatedTabRecord {
        HibernatedTabRecord(
            tabId: tabId,
            url: url,
            title: title,
            scrollX: scrollX,
            scrollY: scrollY,
            nonSensitiveFormJson: HibernationFormSanitizer.sanitize(nonSensitiveFormJson),
            thumbnailPngData: thumbnailPngData,
            hibernatedAt: hibernatedAt
        )
    }
}

/// Swift-layer defense-in-depth recursive form state sanitizer paired with `CefBridge`'s C++ scrubber.
///
/// Fails closed to `"{}"` on malformed JSON, non-object roots, or excessive nesting depth (> 32).
public enum HibernationFormSanitizer {
    private static let maxDepth = 32

    /// Raw substring tokens checked against lowercased keys.
    private static let sensitiveKeySubstrings: [String] = [
        "password", "passwd", "pwd", "passcode", "passphrase", "pin",
        "cc-", "cc_number", "ccnumber",
        "cc_csc", "cccsc",
        "cc_exp", "ccexp",
        "cc_name", "cc_type",
        "card", "credit", "debit",
        "cvv", "cvc", "csc", "pan",
        "expiry", "expiration", "exp_month", "exp_year", "exp-month", "exp-year",
        "token", "secret", "apikey", "api_key", "api-key",
        "access_key", "access-key", "private_key", "private-key", "client_secret", "client-secret",
        "auth", "bearer", "cookie", "session", "jwt", "oauth",
        "ssn", "social_security", "social-security", "iban", "routing", "bank_account", "bank-account",
        "otp", "totp", "mfa", "2fa", "recovery_code", "recovery-code", "seed_phrase", "mnemonic",
    ]

    /// Normalized (punctuation-stripped) exact or substring matches to catch `ccNumber`, `api.key`, etc.
    private static let sensitiveNormalizedTokens: [String] = [
        "password", "passwd", "passcode",
        "ccnumber", "cccsc", "ccexp", "ccname", "cctype",
        "creditcard", "debitcard", "cardnumber", "cardno", "securitycode",
        "cvv", "cvc", "csc",
        "apikey", "accesskey", "privatekey", "secretkey", "clientsecret",
        "accesstoken", "refreshtoken", "idtoken", "authtoken", "bearertoken", "csrftoken",
        "token", "secret", "authorization", "bearer",
        "ssn", "socialsecurity", "iban", "routingnumber", "bankaccount",
        "seedphrase", "mnemonic", "recoverycode",
    ]

    /// High-confidence API key / credential prefixes and token formats.
    private static let apiKeyPatterns: [NSRegularExpression] = {
        let patterns = [
            // OpenAI / OpenRouter / Anthropic / DeepSeek / Stripe / generic `sk-` keys
            #"(?i)\bsk-(?:proj-|or-v1-|ant-|live-|test-)?[A-Za-z0-9_\-]{12,}\b"#,
            #"\b(?:sk|pk|rk)_(?:live|test)_[A-Za-z0-9]{12,}\b"#,
            // Google / Gemini API keys
            #"\bAIza[0-9A-Za-z_\-]{20,}\b"#,
            // Groq API keys
            #"\bgsk_[A-Za-z0-9]{16,}\b"#,
            // GitHub personal / fine-grained / OAuth tokens
            #"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}\b"#,
            #"\bgithub_pat_[A-Za-z0-9_]{20,}\b"#,
            // AWS Access Key IDs
            #"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#,
            // Slack tokens
            #"\bxox[baprs]-[A-Za-z0-9\-]{10,}\b"#,
            // HuggingFace / Perplexity / Anthropic / generic prefixed tokens
            #"\bhf_[A-Za-z0-9]{20,}\b"#,
            #"\bpplx-[A-Za-z0-9]{20,}\b"#,
            // JWT (3 dot-separated base64url segments starting with eyJ)
            #"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\b"#,
            // Authorization Bearer header values
            #"(?i)\bBearer\s+[A-Za-z0-9\-._~+/]+=*"#,
            // PEM private key blocks
            #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"#,
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0, options: []) }
    }()

    /// Recursively scrubs a raw form-state JSON object string, returning a deterministic JSON object string.
    public static func sanitize(_ rawJson: String) -> String {
        let trimmed = rawJson.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            return "{}"
        }

        guard let parsed = try? JSONSerialization.jsonObject(with: data, options: []),
              let rootDict = parsed as? [String: Any]
        else {
            return "{}"
        }

        var depthExceeded = false
        guard let cleaned = sanitizeValue(rootDict, depth: 0, depthExceeded: &depthExceeded) as? [String: Any],
              !depthExceeded
        else {
            return "{}"
        }

        guard let encoded = try? JSONSerialization.data(
            withJSONObject: cleaned,
            options: [.sortedKeys]
        ),
            let output = String(data: encoded, encoding: .utf8)
        else {
            return "{}"
        }
        return output
    }

    /// Returns `true` if the field name indicates a sensitive credential, payment card, or secret field.
    public static func isSensitiveFieldKey(_ key: String) -> Bool {
        let lower = key.lowercased()
        for keyword in sensitiveKeySubstrings {
            if lower.contains(keyword) {
                return true
            }
        }

        let normalized = String(lower.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        if normalized == "cc" || normalized == "pin" || normalized == "pwd" {
            return true
        }
        for token in sensitiveNormalizedTokens {
            if normalized.contains(token) {
                return true
            }
        }
        return false
    }

    /// Returns `true` if a string value contains a Luhn-valid payment card number or known API key / token format.
    public static func containsSensitiveValue(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        if looksLikeLuhnCardNumber(trimmed) || containsEmbeddedLuhnCardNumber(trimmed) {
            return true
        }

        let nsRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        for regex in apiKeyPatterns {
            if regex.firstMatch(in: trimmed, options: [], range: nsRange) != nil {
                return true
            }
        }

        return false
    }

    /// Checks whether the entire string is a 13–19 digit payment card number (allowing spaces/hyphens)
    /// that satisfies the Luhn checksum.
    public static func looksLikeLuhnCardNumber(_ text: String) -> Bool {
        var digits: [Int] = []
        digits.reserveCapacity(20)

        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v >= 48 && v <= 57 {
                if digits.count >= 20 {
                    return false
                }
                digits.append(Int(v - 48))
            } else if v == 32 || v == 45 {
                continue
            } else {
                return false
            }
        }

        return isValidLuhn(digits)
    }

    /// Scans free-form text (e.g. a note or comment draft) for embedded 13–19 digit Luhn card numbers.
    private static func containsEmbeddedLuhnCardNumber(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        var index = 0
        while index < scalars.count {
            let v = scalars[index].value
            if v >= 48 && v <= 57 {
                // Ensure the candidate does not start mid-word/mid-number.
                if index > 0 {
                    let prev = scalars[index - 1].value
                    if prev >= 48 && prev <= 57 {
                        index += 1
                        continue
                    }
                }

                var digits: [Int] = []
                var cursor = index
                var lastDigitCursor = index
                var separatorRun = 0

                while cursor < scalars.count {
                    let cur = scalars[cursor].value
                    if cur >= 48 && cur <= 57 {
                        digits.append(Int(cur - 48))
                        lastDigitCursor = cursor
                        separatorRun = 0
                        if digits.count > 19 {
                            break
                        }
                    } else if cur == 32 || cur == 45 {
                        separatorRun += 1
                        if separatorRun > 1 {
                            break
                        }
                    } else {
                        break
                    }
                    cursor += 1
                }

                if digits.count >= 13 && digits.count <= 19 && isValidLuhn(digits) {
                    return true
                }
                index = max(index + 1, lastDigitCursor + 1)
            } else {
                index += 1
            }
        }
        return false
    }

    private static func isValidLuhn(_ digits: [Int]) -> Bool {
        guard digits.count >= 13 && digits.count <= 19 else {
            return false
        }
        // Reject all-zero sequences which trivially satisfy mod-10 checksum.
        if digits.allSatisfy({ $0 == 0 }) {
            return false
        }
        var sum = 0
        var shouldDouble = false
        for digit in digits.reversed() {
            var value = digit
            if shouldDouble {
                value *= 2
                if value > 9 {
                    value -= 9
                }
            }
            sum += value
            shouldDouble.toggle()
        }
        return (sum % 10) == 0
    }

    private static func sanitizeValue(
        _ value: Any,
        depth: Int,
        depthExceeded: inout Bool
    ) -> Any? {
        if depth > maxDepth {
            depthExceeded = true
            return nil
        }

        if let dict = value as? [String: Any] {
            var cleaned: [String: Any] = [:]
            cleaned.reserveCapacity(dict.count)
            for (key, nested) in dict {
                if isSensitiveFieldKey(key) {
                    continue
                }
                if let sanitizedNested = sanitizeValue(nested, depth: depth + 1, depthExceeded: &depthExceeded) {
                    cleaned[key] = sanitizedNested
                }
                if depthExceeded {
                    return nil
                }
            }
            return cleaned
        }

        if let array = value as? [Any] {
            var cleaned: [Any] = []
            cleaned.reserveCapacity(array.count)
            for elem in array {
                if let sanitizedElem = sanitizeValue(elem, depth: depth + 1, depthExceeded: &depthExceeded) {
                    cleaned.append(sanitizedElem)
                }
                if depthExceeded {
                    return nil
                }
            }
            return cleaned
        }

        if let str = value as? String {
            if containsSensitiveValue(str) {
                return nil
            }
            // If a string value itself encodes a JSON object, recursively scrub embedded JSON fields too.
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
               let nestedData = trimmed.data(using: .utf8),
               let nestedObj = try? JSONSerialization.jsonObject(with: nestedData, options: []),
               nestedObj is [String: Any]
            {
                return sanitize(trimmed)
            }
            return str
        }

        if value is NSNumber || value is NSNull {
            return value
        }

        return nil
    }
}

/// Errors raised by `TabHibernationStore` during `0600` disk persistence.
public enum TabHibernationStoreError: Error, LocalizedError, Sendable {
    case directoryCreationFailed(String)
    case atomicWriteFailed(String, errnoCode: Int32)

    public var errorDescription: String? {
        switch self {
        case .directoryCreationFailed(let path):
            return "Failed to create hibernation storage directory at \(path)."
        case .atomicWriteFailed(let path, let code):
            return "Failed to atomically write 0600 hibernation snapshot file at \(path) (errno=\(code))."
        }
    }
}

/// Persists non-sensitive `HibernatedTabRecord` entries to an isolated `0600` JSON file
/// (`hibernation-snapshots.json`) so tabs survive hibernation cleanly without ever writing credentials.
public final class TabHibernationStore: @unchecked Sendable {
    private struct SnapshotEnvelope: Codable {
        let schemaVersion: Int
        let records: [HibernatedTabRecord]
    }

    public static let defaultFileName = "hibernation-snapshots.json"
    private static let currentSchemaVersion = 1

    public let storageURL: URL
    private let lock = OSAllocatedUnfairLock<[UUID: HibernatedTabRecord]>(initialState: [:])

    public var count: Int {
        lock.withLock { $0.count }
    }

    public static func defaultStorageURL() -> URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("com.projectprism.browser.macos", isDirectory: true)
            .appendingPathComponent("hibernation", isDirectory: true)
            .appendingPathComponent(defaultFileName)
    }

    public init(storageURL: URL = TabHibernationStore.defaultStorageURL()) {
        self.storageURL = storageURL
        try? reloadFromDisk()
    }

    /// Saves a hibernation snapshot, re-sanitizing form JSON and persisting atomically with `0600` permissions.
    public func save(_ record: HibernatedTabRecord) throws {
        let cleanRecord = record.sanitized()
        let snapshotRecords: [HibernatedTabRecord] = lock.withLock { map in
            map[cleanRecord.tabId] = cleanRecord
            return map.values.sorted { $0.hibernatedAt < $1.hibernatedAt }
        }
        try persistRecordsToDisk(snapshotRecords)
    }

    /// Saves multiple hibernation snapshots in a single atomic `0600` write (optimal for 29-tab `.critical` bursts).
    public func saveBatch(_ records: [HibernatedTabRecord]) throws {
        guard !records.isEmpty else { return }
        let cleanRecords = records.map { $0.sanitized() }
        let snapshotRecords: [HibernatedTabRecord] = lock.withLock { map in
            for record in cleanRecords {
                map[record.tabId] = record
            }
            return map.values.sorted { $0.hibernatedAt < $1.hibernatedAt }
        }
        try persistRecordsToDisk(snapshotRecords)
    }

    public func record(for tabId: UUID) -> HibernatedTabRecord? {
        lock.withLock { $0[tabId] }
    }

    public func allRecords() -> [HibernatedTabRecord] {
        lock.withLock { map in
            map.values.sorted { $0.hibernatedAt < $1.hibernatedAt }
        }
    }

    public func remove(tabId: UUID) throws {
        let updated: [HibernatedTabRecord]? = lock.withLock { map in
            guard map.removeValue(forKey: tabId) != nil else { return nil }
            return map.values.sorted { $0.hibernatedAt < $1.hibernatedAt }
        }
        if let updated {
            try persistRecordsToDisk(updated)
        }
    }

    public func removeAll() throws {
        lock.withLock { $0.removeAll() }
        let fm = FileManager.default
        if fm.fileExists(atPath: storageURL.path) {
            try fm.removeItem(at: storageURL)
        }
    }

    /// Loads and re-sanitizes persisted hibernation records from `storageURL`.
    public func reloadFromDisk() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: storageURL.path) else {
            lock.withLock { $0.removeAll() }
            return
        }

        let data = try Data(contentsOf: storageURL)
        guard !data.isEmpty else {
            lock.withLock { $0.removeAll() }
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let envelope = try decoder.decode(SnapshotEnvelope.self, from: data)
        var loaded: [UUID: HibernatedTabRecord] = [:]
        loaded.reserveCapacity(envelope.records.count)
        for record in envelope.records {
            let clean = record.sanitized()
            loaded[clean.tabId] = clean
        }

        let finalLoaded = loaded
        lock.withLock { $0 = finalLoaded }
    }

    // MARK: - Strict 0600 Atomic POSIX Persistence

    private func persistRecordsToDisk(_ records: [HibernatedTabRecord]) throws {
        let parentDir = storageURL.deletingLastPathComponent()
        let fm = FileManager.default
        if !fm.fileExists(atPath: parentDir.path) {
            do {
                try fm.createDirectory(
                    at: parentDir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
                )
            } catch {
                throw TabHibernationStoreError.directoryCreationFailed(parentDir.path)
            }
        }

        let envelope = SnapshotEnvelope(
            schemaVersion: Self.currentSchemaVersion,
            records: records.map { $0.sanitized() }
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(envelope)

        let tempURL = parentDir.appendingPathComponent(".\(storageURL.lastPathComponent).tmp-\(UUID().uuidString)")
        try Self.writeAtomicallyWith0600(data: payload, tempURL: tempURL, destinationURL: storageURL)
    }

    private static func writeAtomicallyWith0600(
        data: Data,
        tempURL: URL,
        destinationURL: URL
    ) throws {
        let tempPath = tempURL.path
        let destPath = destinationURL.path

        let fd = tempPath.withCString { cPath in
            Darwin.open(cPath, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, mode_t(0o600))
        }
        guard fd >= 0 else {
            throw TabHibernationStoreError.atomicWriteFailed(tempPath, errnoCode: errno)
        }

        var cleanupTemp = true
        defer {
            Darwin.close(fd)
            if cleanupTemp {
                tempPath.withCString { _ = Darwin.unlink($0) }
            }
        }

        // Enforce exact 0600 permissions independent of process umask before writing any bytes.
        if Darwin.fchmod(fd, mode_t(0o600)) != 0 {
            throw TabHibernationStoreError.atomicWriteFailed(tempPath, errnoCode: errno)
        }

        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let remaining = rawBuffer.count - totalWritten
                let written = Darwin.write(fd, baseAddress.advanced(by: totalWritten), remaining)
                if written < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw TabHibernationStoreError.atomicWriteFailed(tempPath, errnoCode: errno)
                }
                totalWritten += written
            }
        }

        _ = Darwin.fsync(fd)

        let renamed = tempPath.withCString { srcPtr in
            destPath.withCString { dstPtr in
                Darwin.rename(srcPtr, dstPtr)
            }
        }
        guard renamed == 0 else {
            throw TabHibernationStoreError.atomicWriteFailed(destPath, errnoCode: errno)
        }
        cleanupTemp = false

        _ = destPath.withCString { Darwin.chmod($0, mode_t(0o600)) }
    }
}
