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

    private init(
        preSanitizedTabId tabId: UUID,
        url: String,
        title: String,
        scrollX: Double,
        scrollY: Double,
        preSanitizedFormJson: String,
        thumbnailPngData: Data?,
        hibernatedAt: Date
    ) {
        self.tabId = tabId
        self.url = url
        self.title = title
        self.scrollX = scrollX
        self.scrollY = scrollY
        self.nonSensitiveFormJson = preSanitizedFormJson
        self.thumbnailPngData = thumbnailPngData
        self.hibernatedAt = hibernatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case tabId
        case url
        case title
        case scrollX
        case scrollY
        case nonSensitiveFormJson
        case thumbnailPngData
        case hibernatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tabId = try container.decode(UUID.self, forKey: .tabId)
        let url = try container.decode(String.self, forKey: .url)
        let title = try container.decode(String.self, forKey: .title)
        let scrollX = try container.decode(Double.self, forKey: .scrollX)
        let scrollY = try container.decode(Double.self, forKey: .scrollY)
        let rawFormJson = try container.decode(String.self, forKey: .nonSensitiveFormJson)
        let thumbnailPngData = try container.decodeIfPresent(Data.self, forKey: .thumbnailPngData)
        let hibernatedAt = try container.decode(Date.self, forKey: .hibernatedAt)
        self.init(
            tabId: tabId,
            url: url,
            title: title,
            scrollX: scrollX,
            scrollY: scrollY,
            nonSensitiveFormJson: rawFormJson,
            thumbnailPngData: thumbnailPngData,
            hibernatedAt: hibernatedAt
        )
    }

    /// Returns a copy whose `nonSensitiveFormJson` is freshly re-sanitized exactly once.
    public func sanitized() -> HibernatedTabRecord {
        HibernatedTabRecord(
            preSanitizedTabId: tabId,
            url: url,
            title: title,
            scrollX: scrollX,
            scrollY: scrollY,
            preSanitizedFormJson: HibernationFormSanitizer.sanitize(nonSensitiveFormJson),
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
/// (`hibernation-snapshots.json`) with externalized `0600` PNG thumbnails under `thumbnails/`
/// (`0700`) so tabs survive hibernation cleanly without Base64 write amplification or credentials.
public final class TabHibernationStore: @unchecked Sendable {
    private struct PersistedTabRecord: Codable, Sendable {
        let tabId: UUID
        let url: String
        let title: String
        let scrollX: Double
        let scrollY: Double
        let nonSensitiveFormJson: String
        let thumbnailFileName: String?
        /// Legacy v1 inline Base64 thumbnail payload — decoded for backward compatibility ONLY, never encoded.
        let legacyThumbnailPngData: Data?
        let hibernatedAt: Date

        private enum CodingKeys: String, CodingKey {
            case tabId
            case url
            case title
            case scrollX
            case scrollY
            case nonSensitiveFormJson
            case thumbnailFileName
            case legacyThumbnailPngData = "thumbnailPngData"
            case hibernatedAt
        }

        init(record: HibernatedTabRecord, thumbnailFileName: String?) {
            self.tabId = record.tabId
            self.url = record.url
            self.title = record.title
            self.scrollX = record.scrollX
            self.scrollY = record.scrollY
            self.nonSensitiveFormJson = record.nonSensitiveFormJson
            self.thumbnailFileName = thumbnailFileName
            self.legacyThumbnailPngData = nil
            self.hibernatedAt = record.hibernatedAt
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.tabId = try container.decode(UUID.self, forKey: .tabId)
            self.url = try container.decode(String.self, forKey: .url)
            self.title = try container.decode(String.self, forKey: .title)
            self.scrollX = try container.decode(Double.self, forKey: .scrollX)
            self.scrollY = try container.decode(Double.self, forKey: .scrollY)
            self.nonSensitiveFormJson = try container.decode(String.self, forKey: .nonSensitiveFormJson)
            self.thumbnailFileName = try container.decodeIfPresent(String.self, forKey: .thumbnailFileName)
            self.legacyThumbnailPngData = try container.decodeIfPresent(Data.self, forKey: .legacyThumbnailPngData)
            self.hibernatedAt = try container.decode(Date.self, forKey: .hibernatedAt)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(tabId, forKey: .tabId)
            try container.encode(url, forKey: .url)
            try container.encode(title, forKey: .title)
            try container.encode(scrollX, forKey: .scrollX)
            try container.encode(scrollY, forKey: .scrollY)
            try container.encode(nonSensitiveFormJson, forKey: .nonSensitiveFormJson)
            try container.encodeIfPresent(thumbnailFileName, forKey: .thumbnailFileName)
            try container.encode(hibernatedAt, forKey: .hibernatedAt)
        }
    }

    private struct SnapshotEnvelope: Codable, Sendable {
        let schemaVersion: Int
        let records: [PersistedTabRecord]
    }

    private struct CachedEntry: Sendable {
        var record: HibernatedTabRecord
        var thumbnailFileName: String?
        var externalThumbnailWritten: Bool
    }

    public static let defaultFileName = "hibernation-snapshots.json"
    private static let thumbnailsDirectoryName = "thumbnails"
    private static let currentSchemaVersion = 2
    private static let maxThumbnailByteCount = 32 * 1024 * 1024

    public let storageURL: URL
    public var thumbnailsDirectoryURL: URL {
        storageURL
            .deletingLastPathComponent()
            .appendingPathComponent(Self.thumbnailsDirectoryName, isDirectory: true)
    }

    /// Serializes all mutations (`save`, `saveBatch`, `remove`, `removeAll`, `reloadFromDisk`)
    /// together with atomic disk persistence so memory state and on-disk snapshots stay strictly linearizable.
    private let mutationLock = NSLock()
    /// Protects fast, non-blocking reads (`count`, `record(for:)`, `allRecords()`) from disk I/O stalls.
    /// Lock acquisition order is ALWAYS `mutationLock` -> `cacheLock`.
    private let cacheLock = OSAllocatedUnfairLock<[UUID: CachedEntry]>(initialState: [:])

    public var count: Int {
        cacheLock.withLock { $0.count }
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

    /// Saves a hibernation snapshot, sanitizing form JSON once and persisting atomically with `0600` permissions.
    public func save(_ record: HibernatedTabRecord) throws {
        let cleanRecord = record.sanitized()
        try saveSanitizedBatch([cleanRecord])
    }

    /// Saves multiple hibernation snapshots in a single serialized atomic `0600` write (optimal for 29-tab `.critical` bursts).
    public func saveBatch(_ records: [HibernatedTabRecord]) throws {
        guard !records.isEmpty else { return }
        let cleanRecords = records.map { $0.sanitized() }
        try saveSanitizedBatch(cleanRecords)
    }

    public func record(for tabId: UUID) -> HibernatedTabRecord? {
        cacheLock.withLock { $0[tabId]?.record }
    }

    public func allRecords() -> [HibernatedTabRecord] {
        cacheLock.withLock { map in
            map.values
                .map(\.record)
                .sorted(by: Self.isOrderedBefore)
        }
    }

    public func remove(tabId: UUID) throws {
        try mutationLock.withLock {
            var nextEntries = cacheLock.withLock { $0 }
            guard let removed = nextEntries.removeValue(forKey: tabId) else {
                return
            }

            // Migrate any remaining legacy inline thumbnails before rewriting v2 JSON so no thumbnail is lost.
            let newlyCreatedThumbnails = try writePendingLegacyThumbnailsLocked(entries: &nextEntries)
            do {
                try persistEntriesToDiskLocked(nextEntries)
            } catch {
                for url in newlyCreatedThumbnails {
                    Self.unlinkIfExists(url)
                }
                throw error
            }

            let committedEntries = nextEntries
            cacheLock.withLock { $0 = committedEntries }

            let fileToRemove = removed.thumbnailFileName ?? Self.thumbnailFileName(for: tabId)
            removeThumbnailFile(named: fileToRemove)
        }
    }

    public func removeAll() throws {
        try mutationLock.withLock {
            let currentEntries = cacheLock.withLock { $0 }
            var thumbnailFilesToRemove: Set<String> = []
            thumbnailFilesToRemove.reserveCapacity(currentEntries.count)
            for (tabId, entry) in currentEntries {
                if let fileName = entry.thumbnailFileName {
                    thumbnailFilesToRemove.insert(fileName)
                }
                thumbnailFilesToRemove.insert(Self.thumbnailFileName(for: tabId))
            }

            // Also inspect the on-disk snapshot for this store (if present) so stale entries from disk
            // are cleaned up without touching thumbnails belonging to sibling windows sharing the same directory.
            let fm = FileManager.default
            if fm.fileExists(atPath: storageURL.path) {
                if let data = try? Data(contentsOf: storageURL), !data.isEmpty {
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    if let envelope = try? decoder.decode(SnapshotEnvelope.self, from: data) {
                        for persisted in envelope.records {
                            if let fileName = persisted.thumbnailFileName {
                                thumbnailFilesToRemove.insert(fileName)
                            }
                            thumbnailFilesToRemove.insert(Self.thumbnailFileName(for: persisted.tabId))
                        }
                    }
                }
                try fm.removeItem(at: storageURL)
            }

            for fileName in thumbnailFilesToRemove {
                removeThumbnailFile(named: fileName)
            }

            cacheLock.withLock { $0.removeAll() }
        }
    }

    /// Loads and sanitizes persisted hibernation records (including external `0600` PNGs and legacy inline Base64) from `storageURL`.
    public func reloadFromDisk() throws {
        try mutationLock.withLock {
            let fm = FileManager.default
            guard fm.fileExists(atPath: storageURL.path) else {
                cacheLock.withLock { $0.removeAll() }
                return
            }

            let data = try Data(contentsOf: storageURL)
            guard !data.isEmpty else {
                cacheLock.withLock { $0.removeAll() }
                return
            }

            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let envelope = try decoder.decode(SnapshotEnvelope.self, from: data)

            var loaded: [UUID: CachedEntry] = [:]
            loaded.reserveCapacity(envelope.records.count)
            for persisted in envelope.records {
                let resolvedThumbnail: Data?
                let resolvedFileName: String?
                let isExternal: Bool

                if let fileName = persisted.thumbnailFileName,
                   let externalData = readThumbnailDataSafely(fileName: fileName)
                {
                    resolvedThumbnail = externalData
                    resolvedFileName = fileName
                    isExternal = true
                } else if let legacyData = persisted.legacyThumbnailPngData {
                    resolvedThumbnail = legacyData
                    resolvedFileName = nil
                    isExternal = false
                } else {
                    resolvedThumbnail = nil
                    resolvedFileName = nil
                    isExternal = false
                }

                // `HibernatedTabRecord.init` sanitizes `nonSensitiveFormJson` exactly once.
                let cleanRecord = HibernatedTabRecord(
                    tabId: persisted.tabId,
                    url: persisted.url,
                    title: persisted.title,
                    scrollX: persisted.scrollX,
                    scrollY: persisted.scrollY,
                    nonSensitiveFormJson: persisted.nonSensitiveFormJson,
                    thumbnailPngData: resolvedThumbnail,
                    hibernatedAt: persisted.hibernatedAt
                )
                loaded[cleanRecord.tabId] = CachedEntry(
                    record: cleanRecord,
                    thumbnailFileName: resolvedFileName,
                    externalThumbnailWritten: isExternal
                )
            }

            let finalLoaded = loaded
            cacheLock.withLock { $0 = finalLoaded }
        }
    }

    // MARK: - Serialized Write & External Thumbnail Management

    private func saveSanitizedBatch(_ cleanRecords: [HibernatedTabRecord]) throws {
        try mutationLock.withLock {
            var nextEntries = cacheLock.withLock { $0 }

            // Coalesce duplicate tabIds within the same batch (last write wins).
            var deduplicatedIncoming: [UUID: HibernatedTabRecord] = [:]
            deduplicatedIncoming.reserveCapacity(cleanRecords.count)
            var orderedIncomingIds: [UUID] = []
            orderedIncomingIds.reserveCapacity(cleanRecords.count)
            for record in cleanRecords {
                if deduplicatedIncoming[record.tabId] == nil {
                    orderedIncomingIds.append(record.tabId)
                }
                deduplicatedIncoming[record.tabId] = record
            }

            var thumbnailsToWrite: [(tabId: UUID, fileName: String, data: Data, existedPreviously: Bool)] = []
            var thumbnailFilesToDeleteAfterCommit: Set<String> = []

            for tabId in orderedIncomingIds {
                guard let record = deduplicatedIncoming[tabId] else { continue }
                let previous = nextEntries[tabId]
                if let pngData = record.thumbnailPngData {
                    let fileName = Self.thumbnailFileName(for: tabId)
                    let existedPreviously = previous?.externalThumbnailWritten == true
                        && previous?.thumbnailFileName == fileName
                    thumbnailsToWrite.append((tabId, fileName, pngData, existedPreviously))
                    nextEntries[tabId] = CachedEntry(
                        record: record,
                        thumbnailFileName: fileName,
                        externalThumbnailWritten: true
                    )
                    if let oldFileName = previous?.thumbnailFileName, oldFileName != fileName {
                        thumbnailFilesToDeleteAfterCommit.insert(oldFileName)
                    }
                } else {
                    if let oldFileName = previous?.thumbnailFileName {
                        thumbnailFilesToDeleteAfterCommit.insert(oldFileName)
                    }
                    // Also delete canonical filename in case a leftover external PNG exists on disk.
                    thumbnailFilesToDeleteAfterCommit.insert(Self.thumbnailFileName(for: tabId))
                    nextEntries[tabId] = CachedEntry(
                        record: record,
                        thumbnailFileName: nil,
                        externalThumbnailWritten: false
                    )
                }
            }

            // Collect any existing entries loaded from legacy v1 inline-Base64 JSON so they migrate
            // cleanly to external 0600 PNG files before the v2 JSON snapshot replaces the file on disk.
            for (tabId, entry) in nextEntries where deduplicatedIncoming[tabId] == nil {
                if let pngData = entry.record.thumbnailPngData, !entry.externalThumbnailWritten {
                    let fileName = Self.thumbnailFileName(for: tabId)
                    thumbnailsToWrite.append((tabId, fileName, pngData, false))
                    nextEntries[tabId] = CachedEntry(
                        record: entry.record,
                        thumbnailFileName: fileName,
                        externalThumbnailWritten: true
                    )
                }
            }

            var newlyCreatedThumbnailURLs: [URL] = []
            newlyCreatedThumbnailURLs.reserveCapacity(thumbnailsToWrite.count)

            do {
                if !thumbnailsToWrite.isEmpty {
                    let parentDir = storageURL.deletingLastPathComponent()
                    try Self.ensureSecureDirectory(at: parentDir, enforcePermissions: false)
                    let thumbDir = thumbnailsDirectoryURL
                    try Self.ensureSecureDirectory(at: thumbDir, enforcePermissions: true)

                    for item in thumbnailsToWrite {
                        let destinationURL = thumbDir.appendingPathComponent(item.fileName, isDirectory: false)
                        let tempURL = thumbDir.appendingPathComponent(".\(item.fileName).tmp-\(UUID().uuidString)")
                        try Self.writeAtomicallyWith0600(
                            data: item.data,
                            tempURL: tempURL,
                            destinationURL: destinationURL
                        )
                        if !item.existedPreviously {
                            newlyCreatedThumbnailURLs.append(destinationURL)
                        }
                    }
                }

                try persistEntriesToDiskLocked(nextEntries)
            } catch {
                for url in newlyCreatedThumbnailURLs {
                    Self.unlinkIfExists(url)
                }
                throw error
            }

            let committedEntries = nextEntries
            cacheLock.withLock { $0 = committedEntries }

            for fileName in thumbnailFilesToDeleteAfterCommit {
                removeThumbnailFile(named: fileName)
            }
        }
    }

    private func writePendingLegacyThumbnailsLocked(entries: inout [UUID: CachedEntry]) throws -> [URL] {
        var pending: [(tabId: UUID, fileName: String, data: Data)] = []
        for (tabId, entry) in entries {
            if let pngData = entry.record.thumbnailPngData, !entry.externalThumbnailWritten {
                pending.append((tabId, Self.thumbnailFileName(for: tabId), pngData))
            }
        }
        guard !pending.isEmpty else { return [] }

        let parentDir = storageURL.deletingLastPathComponent()
        try Self.ensureSecureDirectory(at: parentDir, enforcePermissions: false)
        let thumbDir = thumbnailsDirectoryURL
        try Self.ensureSecureDirectory(at: thumbDir, enforcePermissions: true)

        var createdURLs: [URL] = []
        createdURLs.reserveCapacity(pending.count)
        do {
            for item in pending {
                let destinationURL = thumbDir.appendingPathComponent(item.fileName, isDirectory: false)
                let tempURL = thumbDir.appendingPathComponent(".\(item.fileName).tmp-\(UUID().uuidString)")
                try Self.writeAtomicallyWith0600(
                    data: item.data,
                    tempURL: tempURL,
                    destinationURL: destinationURL
                )
                createdURLs.append(destinationURL)
                if var updated = entries[item.tabId] {
                    updated.thumbnailFileName = item.fileName
                    updated.externalThumbnailWritten = true
                    entries[item.tabId] = updated
                }
            }
        } catch {
            for url in createdURLs {
                Self.unlinkIfExists(url)
            }
            throw error
        }
        return createdURLs
    }

    // MARK: - Strict 0600 Atomic POSIX Persistence

    private func persistEntriesToDiskLocked(_ entries: [UUID: CachedEntry]) throws {
        let parentDir = storageURL.deletingLastPathComponent()
        try Self.ensureSecureDirectory(at: parentDir, enforcePermissions: false)

        // Records in `entries` are already sanitized once before entering the cache;
        // do NOT redundantly re-run `sanitized()` over every record on each write.
        let persistedRecords = entries.values
            .sorted { Self.isOrderedBefore($0.record, $1.record) }
            .map { entry in
                PersistedTabRecord(
                    record: entry.record,
                    thumbnailFileName: entry.thumbnailFileName
                )
            }

        let envelope = SnapshotEnvelope(
            schemaVersion: Self.currentSchemaVersion,
            records: persistedRecords
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(envelope)

        let tempURL = parentDir.appendingPathComponent(".\(storageURL.lastPathComponent).tmp-\(UUID().uuidString)")
        try Self.writeAtomicallyWith0600(data: payload, tempURL: tempURL, destinationURL: storageURL)
    }

    private func readThumbnailDataSafely(fileName: String) -> Data? {
        guard Self.isSafeThumbnailFileName(fileName) else { return nil }
        let dirFd = thumbnailsDirectoryURL.path.withCString { cDir in
            Darwin.open(cDir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        }
        guard dirFd >= 0 else { return nil }
        defer { Darwin.close(dirFd) }

        let fd = fileName.withCString { cName in
            Darwin.openat(dirFd, cName, O_RDONLY | O_NOFOLLOW)
        }
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0,
              st.st_size <= Int64(Self.maxThumbnailByteCount)
        else {
            return nil
        }

        let expectedSize = Int(st.st_size)
        if expectedSize == 0 {
            return Data()
        }

        var data = Data(count: expectedSize)
        var totalRead = 0
        let ok = data.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let baseAddress = rawBuffer.baseAddress else { return false }
            while totalRead < expectedSize {
                let bytesRead = Darwin.read(fd, baseAddress.advanced(by: totalRead), expectedSize - totalRead)
                if bytesRead < 0 {
                    if errno == EINTR {
                        continue
                    }
                    return false
                }
                if bytesRead == 0 {
                    break
                }
                totalRead += bytesRead
            }
            return true
        }
        guard ok else { return nil }
        if totalRead != expectedSize {
            data.count = totalRead
        }
        return data
    }

    private func removeThumbnailFile(named fileName: String) {
        guard Self.isSafeThumbnailFileName(fileName) else { return }
        let fileURL = thumbnailsDirectoryURL.appendingPathComponent(fileName, isDirectory: false)
        Self.unlinkIfExists(fileURL)
    }

    private static func thumbnailFileName(for tabId: UUID) -> String {
        "\(tabId.uuidString).png"
    }

    private static func isSafeThumbnailFileName(_ fileName: String) -> Bool {
        guard !fileName.isEmpty,
              fileName != ".",
              fileName != "..",
              !fileName.contains("/"),
              !fileName.contains("\\"),
              !fileName.contains("\0"),
              !fileName.contains(".."),
              fileName.hasSuffix(".png")
        else {
            return false
        }
        return true
    }

    private static func isOrderedBefore(_ lhs: HibernatedTabRecord, _ rhs: HibernatedTabRecord) -> Bool {
        if lhs.hibernatedAt != rhs.hibernatedAt {
            return lhs.hibernatedAt < rhs.hibernatedAt
        }
        return lhs.tabId.uuidString < rhs.tabId.uuidString
    }

    private static func unlinkIfExists(_ url: URL) {
        _ = url.path.withCString { Darwin.unlink($0) }
    }

    private static func ensureSecureDirectory(at directoryURL: URL, enforcePermissions: Bool) throws {
        let path = directoryURL.path
        var st = stat()
        let lstatResult = path.withCString { Darwin.lstat($0, &st) }
        if lstatResult == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                throw TabHibernationStoreError.directoryCreationFailed(path)
            }
            if enforcePermissions {
                guard path.withCString({ Darwin.chmod($0, mode_t(0o700)) }) == 0 else {
                    throw TabHibernationStoreError.directoryCreationFailed(path)
                }
            }
            return
        }

        let fm = FileManager.default
        do {
            try fm.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        } catch {
            throw TabHibernationStoreError.directoryCreationFailed(path)
        }

        if enforcePermissions {
            guard path.withCString({ Darwin.chmod($0, mode_t(0o700)) }) == 0 else {
                throw TabHibernationStoreError.directoryCreationFailed(path)
            }
        }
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
