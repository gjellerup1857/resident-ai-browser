import Darwin
import Foundation
import PrismCoreService
import SQLite3

// ============================================================================
// Project Prism for macOS — Local-First Browsing Memory Store (SQLite FTS5 + Sparse Vector)
// ============================================================================
// 100% local on-device storage & computation with zero network calls:
// - SQLite database stored with strict POSIX `0600` file permissions (WAL + FTS5 + sparse TF-IDF)
// - Bilingual tokenization (ASCII stemming + CJK bigrams) + natural-language temporal query parsing
// - Hybrid FTS5 BM25 + sparse TF-IDF cosine ranking
// - Related-topic and claim/stance contradiction detection
// - Strict privacy boundaries:
//     * Incognito tabs: 0 bytes written, 0 lookups
//     * Non-HTTP(S) schemes (`prism://`, `file://`, `javascript:`, `data:`): 0 bytes written
//     * Zero-AI sensitive domains (banking, medical, password vaults, tax): 0 bytes indexed via `ZeroAiPolicyEvaluator`
//     * Secret-bearing sentences (API keys, Bearer tokens, Luhn-valid card PANs): redacted / dropped before persistence

/// Cross-window broadcast posted whenever local browsing memory entries change.
public enum LocalBrowsingMemoryBroadcast {
    public static let didChangeNotification = Notification.Name(
        "com.projectprism.browser.localBrowsingMemory.didChange"
    )
}

/// Relationship classification between the currently viewed page and a stored memory.
public enum LocalMemoryRelationType: String, Sendable, Equatable, Hashable, Codable {
    case related
    case contradicts
}

/// Natural-language temporal constraint extracted from a user search query.
public struct LocalMemoryTemporalWindow: Sendable, Equatable, Hashable {
    public let startDate: Date
    public let endDate: Date
    public let label: String

    public init(startDate: Date, endDate: Date, label: String) {
        self.startDate = startDate
        self.endDate = endDate
        self.label = label
    }
}

/// Persisted local browsing memory entry.
public struct LocalBrowsingMemoryEntry: Identifiable, Sendable, Equatable, Hashable, Codable {
    public let id: String
    public let url: String
    public let origin: String
    public let title: String
    public let summary: String
    public let keyClaims: [String]
    public let tokenWeights: [String: Double]
    public let visitedAt: Date

    public init(
        id: String,
        url: String,
        origin: String,
        title: String,
        summary: String,
        keyClaims: [String],
        tokenWeights: [String: Double],
        visitedAt: Date
    ) {
        self.id = id
        self.url = url
        self.origin = origin
        self.title = title
        self.summary = summary
        self.keyClaims = keyClaims
        self.tokenWeights = tokenWeights
        self.visitedAt = visitedAt
    }
}

/// Persisted knowledge-graph link stored in `browsing_memory_links`.
public struct LocalBrowsingMemoryLink: Sendable, Equatable, Hashable, Codable {
    public let sourceID: String
    public let targetID: String
    public let relationType: LocalMemoryRelationType
    public let score: Double
    public let rationale: String

    public init(
        sourceID: String,
        targetID: String,
        relationType: LocalMemoryRelationType,
        score: Double,
        rationale: String
    ) {
        self.sourceID = sourceID
        self.targetID = targetID
        self.relationType = relationType
        self.score = score
        self.rationale = rationale
    }
}

/// Ranked semantic history search result returned by `LocalBrowsingMemoryStore.semanticSearch`.
public struct LocalMemorySearchHit: Identifiable, Sendable, Equatable, Hashable {
    public var id: String { entry.id }
    public let entry: LocalBrowsingMemoryEntry
    public let score: Double
    public let bm25Score: Double
    public let cosineScore: Double
    public let matchedSnippet: String
    public let matchedTerms: [String]
    public let parsedTimeRangeLabel: String?

    public init(
        entry: LocalBrowsingMemoryEntry,
        score: Double,
        bm25Score: Double,
        cosineScore: Double,
        matchedSnippet: String,
        matchedTerms: [String],
        parsedTimeRangeLabel: String?
    ) {
        self.entry = entry
        self.score = score
        self.bm25Score = bm25Score
        self.cosineScore = cosineScore
        self.matchedSnippet = matchedSnippet
        self.matchedTerms = matchedTerms
        self.parsedTimeRangeLabel = parsedTimeRangeLabel
    }
}

/// Proactive relation or viewpoint-contradiction hint surfaced while reading a webpage.
public struct LocalMemoryRelationHint: Identifiable, Sendable, Equatable, Hashable {
    public var id: String { "\(relationType.rawValue):\(targetEntry.id)" }
    public let targetEntry: LocalBrowsingMemoryEntry
    public let relationType: LocalMemoryRelationType
    public let score: Double
    public let rationale: String
    public let sharedTerms: [String]

    public init(
        targetEntry: LocalBrowsingMemoryEntry,
        relationType: LocalMemoryRelationType,
        score: Double,
        rationale: String,
        sharedTerms: [String]
    ) {
        self.targetEntry = targetEntry
        self.relationType = relationType
        self.score = score
        self.rationale = rationale
        self.sharedTerms = sharedTerms
    }
}

// MARK: - Local SQLite FTS5 + Sparse Vector Browsing Memory Store

private let prismSqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Thread-safe, 100% local SQLite (`0600`) browsing memory & semantic history store.
public final class LocalBrowsingMemoryStore: @unchecked Sendable {
    /// Shared default on-disk instance stored under Application Support (`0600`).
    public static let shared = LocalBrowsingMemoryStore(storageURL: defaultStorageURL())

    private let lock = NSLock()
    private var db: OpaquePointer?
    private let fts5Enabled: Bool
    private let zeroAiEvaluator: ZeroAiPolicyEvaluator
    private let securityPolicyProvider: (@Sendable () -> SecurityPolicyConfig)?
    private let notificationCenter: NotificationCenter

    /// On-disk SQLite file path, or `nil` when running in-memory.
    public let storageFilePath: String?

    /// Returns `true` when SQLite FTS5 full-text virtual table is active.
    public var isFTS5Enabled: Bool {
        fts5Enabled
    }

    /// Default path: `~/Library/Application Support/com.projectprism.browser.macos/memory/browsing_memory.sqlite3`.
    public static func defaultStorageURL() -> URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return appSupport
            .appendingPathComponent("com.projectprism.browser.macos", isDirectory: true)
            .appendingPathComponent("memory", isDirectory: true)
            .appendingPathComponent("browsing_memory.sqlite3", isDirectory: false)
    }

    /// Opens an on-disk (`0600`) or in-memory (`storageURL == nil`) browsing memory store.
    public init(
        storageURL: URL? = nil,
        zeroAiConfigPath: String = "",
        securityPolicyProvider: (@Sendable () -> SecurityPolicyConfig)? = nil,
        notificationCenter: NotificationCenter = .default
    ) {
        self.zeroAiEvaluator = ZeroAiPolicyEvaluator(zeroAiConfigPath: zeroAiConfigPath)
        self.securityPolicyProvider = securityPolicyProvider
        self.notificationCenter = notificationCenter

        let openTarget: String
        if let storageURL {
            let dirURL = storageURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(
                at: dirURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
            self.storageFilePath = storageURL.path
            openTarget = storageURL.path
        } else {
            self.storageFilePath = nil
            openTarget = ":memory:"
        }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(openTarget, &handle, flags, nil) == SQLITE_OK, let opened = handle {
            self.db = opened
            sqlite3_busy_timeout(opened, 3000)
            Self.enforceRestrictivePermissions(atPath: self.storageFilePath)
            self.fts5Enabled = Self.initializeSchema(db: opened)
            Self.enforceRestrictivePermissions(atPath: self.storageFilePath)
        } else {
            if let handle {
                sqlite3_close_v2(handle)
            }
            var fallback: OpaquePointer?
            if sqlite3_open_v2(":memory:", &fallback, flags, nil) == SQLITE_OK, let mem = fallback {
                self.db = mem
                self.fts5Enabled = Self.initializeSchema(db: mem)
            } else {
                self.db = nil
                self.fts5Enabled = false
            }
        }
    }

    deinit {
        lock.lock()
        let handle = db
        db = nil
        lock.unlock()
        if let handle {
            sqlite3_close_v2(handle)
        }
    }

    // MARK: - Public API

    /// Indexes a visited webpage locally if and only if:
    /// 1. `isIncognito == false`
    /// 2. `url` is strictly `http://` or `https://`
    /// 3. `url` is NOT blocked by Zero-AI sensitive domain rules
    /// 4. Page contains non-empty, non-secret indexable text
    @discardableResult
    public func indexVisitedPage(
        url rawURL: String,
        title rawTitle: String,
        content rawContent: String,
        isIncognito: Bool = false,
        visitedAt: Date = Date(),
        securityPolicy: SecurityPolicyConfig? = nil
    ) -> LocalBrowsingMemoryEntry? {
        guard !isIncognito else { return nil }
        guard let normalized = MemoryTextEngine.validateAndNormalizeURL(rawURL) else { return nil }

        let effectivePolicy = securityPolicy ?? securityPolicyProvider?() ?? .safeDefault
        guard !zeroAiEvaluator.isBlocked(url: rawURL, policy: effectivePolicy),
              !zeroAiEvaluator.isBlocked(url: normalized.canonicalURL, policy: effectivePolicy)
        else {
            return nil
        }

        let sanitizedTitle = MemoryTextEngine.sanitizeSnippet(rawTitle)
        let safeContent = MemoryTextEngine.sanitizeContentForIndexing(rawContent)
        // Refuse secret-only pages rather than indexing a fallback origin shell.
        guard sanitizedTitle != nil || !safeContent.isEmpty else { return nil }
        let cleanTitle = sanitizedTitle ?? normalized.origin

        let extracted = MemoryTextEngine.extractSummaryAndClaims(title: cleanTitle, content: safeContent)
        let weights = MemoryTextEngine.buildSparseTokenWeights(title: cleanTitle, content: safeContent)
        guard !weights.isEmpty else { return nil }

        let segmentedTokens = MemoryTextEngine.buildFTSTokenStream(
            title: cleanTitle,
            summary: extracted.summary,
            claims: extracted.claims,
            weights: weights
        )
        let entryID = MemoryTextEngine.stableMemoryID(for: normalized.canonicalURL)
        let entry = LocalBrowsingMemoryEntry(
            id: entryID,
            url: normalized.canonicalURL,
            origin: normalized.origin,
            title: cleanTitle,
            summary: extracted.summary,
            keyClaims: extracted.claims,
            tokenWeights: weights,
            visitedAt: visitedAt
        )

        let claimsJSON = (try? JSONEncoder().encode(entry.keyClaims)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let weightsJSON = (try? JSONEncoder().encode(entry.tokenWeights)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let visitedEpoch = Int64(visitedAt.timeIntervalSince1970)

        let saved: Bool = withDatabaseLocked { db in
            let existing = Self.loadAllEntriesLocked(db: db)

            let upsertSQL = """
            INSERT INTO browsing_memory_entries
                (id, url, origin, title, summary, key_claims_json, token_weights_json, visited_at_epoch)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
            ON CONFLICT(url) DO UPDATE SET
                id = excluded.id,
                origin = excluded.origin,
                title = excluded.title,
                summary = excluded.summary,
                key_claims_json = excluded.key_claims_json,
                token_weights_json = excluded.token_weights_json,
                visited_at_epoch = excluded.visited_at_epoch;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, upsertSQL, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                return false
            }
            defer { sqlite3_finalize(stmt) }

            Self.bindText(stmt, index: 1, value: entry.id)
            Self.bindText(stmt, index: 2, value: entry.url)
            Self.bindText(stmt, index: 3, value: entry.origin)
            Self.bindText(stmt, index: 4, value: entry.title)
            Self.bindText(stmt, index: 5, value: entry.summary)
            Self.bindText(stmt, index: 6, value: claimsJSON)
            Self.bindText(stmt, index: 7, value: weightsJSON)
            sqlite3_bind_int64(stmt, 8, visitedEpoch)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                return false
            }

            if self.fts5Enabled {
                Self.deleteFTSEntryLocked(db: db, entryID: entry.id)
                Self.insertFTSEntryLocked(
                    db: db,
                    entryID: entry.id,
                    title: entry.title,
                    summary: entry.summary,
                    segmentedTokens: segmentedTokens
                )
            }

            // Refresh directed knowledge-graph links from this entry to existing memories.
            Self.deleteOutgoingLinksLocked(db: db, sourceID: entry.id)
            for candidate in existing where candidate.id != entry.id && candidate.url != entry.url {
                if let relation = MemoryTextEngine.evaluateRelation(
                    currentTitle: entry.title,
                    currentContent: safeContent,
                    currentWeights: entry.tokenWeights,
                    candidate: candidate
                ) {
                    Self.upsertLinkLocked(
                        db: db,
                        link: LocalBrowsingMemoryLink(
                            sourceID: entry.id,
                            targetID: candidate.id,
                            relationType: relation.type,
                            score: relation.score,
                            rationale: relation.rationale
                        )
                    )
                }
            }

            Self.enforceRestrictivePermissions(atPath: self.storageFilePath)
            return true
        } ?? false

        if saved {
            postDidChange()
            return entry
        }
        return nil
    }

    /// Hybrid FTS5 BM25 + sparse TF-IDF cosine semantic search supporting Chinese & English
    /// natural-language temporal expressions (e.g. "上週看過那篇講 Cloudflare Workers 記憶體限制的文章").
    public func semanticSearch(
        query rawQuery: String,
        limit: Int = 10,
        referenceDate: Date = Date()
    ) -> [LocalMemorySearchHit] {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }

        let parsed = MemoryTextEngine.parseTemporalQuery(trimmed, referenceDate: referenceDate)
        let queryTokens = MemoryTextEngine.tokenizeBilingual(parsed.semanticQuery, filterQueryStopwords: true)
        let queryTokenSet = Set(queryTokens)

        return withDatabaseLocked { db in
            let allEntries = Self.loadAllEntriesLocked(db: db)
            guard !allEntries.isEmpty else { return [] }

            let candidates: [LocalBrowsingMemoryEntry]
            if let window = parsed.window {
                candidates = allEntries.filter { entry in
                    entry.visitedAt >= window.startDate && entry.visitedAt <= window.endDate
                }
            } else {
                candidates = allEntries
            }
            guard !candidates.isEmpty else { return [] }

            // Pure temporal query (e.g. "昨天看過的文章"): return chronologically.
            if queryTokens.isEmpty {
                return candidates
                    .sorted { $0.visitedAt > $1.visitedAt }
                    .prefix(limit)
                    .map { entry in
                        LocalMemorySearchHit(
                            entry: entry,
                            score: 1.0,
                            bm25Score: 0.0,
                            cosineScore: 0.0,
                            matchedSnippet: entry.summary,
                            matchedTerms: [],
                            parsedTimeRangeLabel: parsed.window?.label
                        )
                    }
            }

            // 1. Native SQLite FTS5 BM25 scores (inverted index acceleration).
            let ftsScores: [String: Double]
            if self.fts5Enabled {
                ftsScores = Self.queryFTS5BM25ScoresLocked(db: db, queryTokens: queryTokens)
            } else {
                ftsScores = [:]
            }

            // 2. Corpus DF & IDF + local BM25 + sparse TF-IDF cosine fusion.
            let docCount = Double(candidates.count)
            var df: [String: Int] = [:]
            var docTFs: [String: ([String: Double], Double)] = [:]
            var totalDL = 0.0

            for entry in candidates {
                var tfMap: [String: Double] = [:]
                for tok in MemoryTextEngine.tokenizeBilingual(entry.title, filterQueryStopwords: false) {
                    tfMap[tok, default: 0.0] += 2.2
                }
                for tok in MemoryTextEngine.tokenizeBilingual(entry.summary, filterQueryStopwords: false) {
                    tfMap[tok, default: 0.0] += 1.0
                }
                for claim in entry.keyClaims {
                    for tok in MemoryTextEngine.tokenizeBilingual(claim, filterQueryStopwords: false) {
                        tfMap[tok, default: 0.0] += 0.9
                    }
                }
                for tok in entry.tokenWeights.keys where tfMap[tok] == nil {
                    tfMap[tok] = 1.0
                }
                for tok in tfMap.keys {
                    df[tok, default: 0] += 1
                }
                let dl = max(1.0, tfMap.values.reduce(0.0, +))
                totalDL += dl
                docTFs[entry.id] = (tfMap, dl)
            }

            let avgDL = max(1.0, totalDL / docCount)
            var idfMap: [String: Double] = [:]
            idfMap.reserveCapacity(df.count)
            for (term, freq) in df {
                let f = Double(freq)
                idfMap[term] = max(0.1, log((docCount - f + 0.5) / (f + 0.5) + 1.0))
            }

            let queryVec = MemoryTextEngine.buildSparseTokenWeights(title: parsed.semanticQuery, content: "")
            let k1 = 1.5
            let b = 0.75

            struct RawHit {
                let entry: LocalBrowsingMemoryEntry
                let bm25: Double
                let cosine: Double
                let matchedTerms: [String]
            }

            var rawHits: [RawHit] = []
            var maxBM25 = 0.0

            for entry in candidates {
                let (tfMap, dl) = docTFs[entry.id] ?? ([:], 1.0)
                var localBM25 = 0.0
                var matched = Set<String>()

                for qTerm in queryTokens {
                    if let tf = tfMap[qTerm] {
                        let idf = idfMap[qTerm] ?? 1.0
                        let denom = tf + k1 * (1.0 - b + b * (dl / avgDL))
                        localBM25 += idf * ((tf * (k1 + 1.0)) / max(1e-6, denom))
                        matched.insert(qTerm)
                    }
                }

                let ftsBoost = ftsScores[entry.id] ?? 0.0
                let combinedBM25 = localBM25 + ftsBoost * 0.5
                let cosineResult = MemoryTextEngine.cosineSimilarity(
                    queryVec,
                    entry.tokenWeights,
                    idf: idfMap
                )
                for term in cosineResult.sharedTerms where queryTokenSet.contains(term) {
                    matched.insert(term)
                }

                guard combinedBM25 > 0.0 || cosineResult.score >= 0.08 else {
                    continue
                }
                if combinedBM25 > maxBM25 {
                    maxBM25 = combinedBM25
                }
                rawHits.append(
                    RawHit(
                        entry: entry,
                        bm25: combinedBM25,
                        cosine: cosineResult.score,
                        matchedTerms: matched.sorted()
                    )
                )
            }

            let results = rawHits.map { raw -> LocalMemorySearchHit in
                let normBM25 = maxBM25 > 0.0 ? (raw.bm25 / maxBM25) : 0.0
                let hybridScore = 0.55 * normBM25 + 0.45 * raw.cosine
                let snippet = MemoryTextEngine.pickBestSnippet(
                    entry: raw.entry,
                    queryTokens: queryTokenSet
                )
                return LocalMemorySearchHit(
                    entry: raw.entry,
                    score: hybridScore,
                    bm25Score: raw.bm25,
                    cosineScore: raw.cosine,
                    matchedSnippet: snippet,
                    matchedTerms: raw.matchedTerms,
                    parsedTimeRangeLabel: parsed.window?.label
                )
            }
            .sorted { lhs, rhs in
                if abs(lhs.score - rhs.score) > 1e-6 {
                    return lhs.score > rhs.score
                }
                return lhs.entry.visitedAt > rhs.entry.visitedAt
            }

            return Array(results.prefix(limit))
        } ?? []
    }

    /// Surfaces proactive related-topic or claim/stance contradiction hints when viewing a webpage.
    /// Strictly returns `[]` for incognito tabs or Zero-AI sensitive domains.
    public func findRelatedAndConflictingMemories(
        forURL rawURL: String,
        title rawTitle: String,
        content rawContent: String,
        isIncognito: Bool = false,
        securityPolicy: SecurityPolicyConfig? = nil,
        limit: Int = 5
    ) -> [LocalMemoryRelationHint] {
        guard !isIncognito, limit > 0 else { return [] }
        guard let normalized = MemoryTextEngine.validateAndNormalizeURL(rawURL) else { return [] }

        let effectivePolicy = securityPolicy ?? securityPolicyProvider?() ?? .safeDefault
        guard !zeroAiEvaluator.isBlocked(url: rawURL, policy: effectivePolicy),
              !zeroAiEvaluator.isBlocked(url: normalized.canonicalURL, policy: effectivePolicy)
        else {
            return []
        }

        let safeTitle = MemoryTextEngine.sanitizeSnippet(rawTitle) ?? ""
        let safeContent = MemoryTextEngine.sanitizeContentForIndexing(rawContent)
        guard !safeTitle.isEmpty || !safeContent.isEmpty else { return [] }

        let currentWeights = MemoryTextEngine.buildSparseTokenWeights(title: safeTitle, content: safeContent)
        guard !currentWeights.isEmpty else { return [] }

        return withDatabaseLocked { db in
            let candidates = Self.loadAllEntriesLocked(db: db)
            var hints: [LocalMemoryRelationHint] = []

            for candidate in candidates where candidate.url != normalized.canonicalURL {
                if let evaluated = MemoryTextEngine.evaluateRelation(
                    currentTitle: safeTitle,
                    currentContent: safeContent,
                    currentWeights: currentWeights,
                    candidate: candidate
                ) {
                    hints.append(
                        LocalMemoryRelationHint(
                            targetEntry: candidate,
                            relationType: evaluated.type,
                            score: evaluated.score,
                            rationale: evaluated.rationale,
                            sharedTerms: evaluated.sharedTerms
                        )
                    )
                }
            }

            hints.sort { lhs, rhs in
                let lhsConflict = lhs.relationType == .contradicts
                let rhsConflict = rhs.relationType == .contradicts
                if lhsConflict != rhsConflict {
                    return lhsConflict
                }
                if abs(lhs.score - rhs.score) > 1e-6 {
                    return lhs.score > rhs.score
                }
                return lhs.targetEntry.visitedAt > rhs.targetEntry.visitedAt
            }
            return Array(hints.prefix(limit))
        } ?? []
    }

    /// Lists most recently indexed memories for browsing or diagnostics.
    public func listRecentMemories(limit: Int = 50) -> [LocalBrowsingMemoryEntry] {
        guard limit > 0 else { return [] }
        return withDatabaseLocked { db in
            Array(Self.loadAllEntriesLocked(db: db).prefix(limit))
        } ?? []
    }

    /// Lists persisted knowledge-graph links (`related` / `contradicts`).
    public func listLinks() -> [LocalBrowsingMemoryLink] {
        withDatabaseLocked { db in
            Self.loadAllLinksLocked(db: db)
        } ?? []
    }

    /// Returns total persisted memory entries count.
    public func totalEntryCount() -> Int {
        withDatabaseLocked { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM browsing_memory_entries;", -1, &stmt, nil) == SQLITE_OK,
                  let stmt
            else {
                return 0
            }
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                return Int(sqlite3_column_int64(stmt, 0))
            }
            return 0
        } ?? 0
    }

    /// Deletes a single memory entry by its ID (cascading to FTS5 & graph links).
    @discardableResult
    public func deleteMemory(id: String) -> Bool {
        let deleted: Bool = withDatabaseLocked { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM browsing_memory_entries WHERE id = ?1;", -1, &stmt, nil) == SQLITE_OK,
                  let stmt
            else {
                return false
            }
            defer { sqlite3_finalize(stmt) }
            Self.bindText(stmt, index: 1, value: id)
            guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
            let changed = sqlite3_changes(db) > 0
            if self.fts5Enabled {
                Self.deleteFTSEntryLocked(db: db, entryID: id)
            }
            return changed
        } ?? false

        if deleted {
            postDidChange()
        }
        return deleted
    }

    /// Deletes a single memory entry matching `url`.
    @discardableResult
    public func deleteMemory(url rawURL: String) -> Bool {
        guard let normalized = MemoryTextEngine.validateAndNormalizeURL(rawURL) else { return false }
        let targetID = MemoryTextEngine.stableMemoryID(for: normalized.canonicalURL)
        return deleteMemory(id: targetID)
    }

    /// Deletes memories visited at or after `cutoff` (for Clear Browsing Data time-range integration).
    @discardableResult
    public func deleteMemories(since cutoff: Date) -> Int {
        let cutoffEpoch = Int64(cutoff.timeIntervalSince1970)
        let deletedCount: Int = withDatabaseLocked { db in
            var idsToDelete: [String] = []
            var selectStmt: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "SELECT id FROM browsing_memory_entries WHERE visited_at_epoch >= ?1;",
                -1,
                &selectStmt,
                nil
            ) == SQLITE_OK, let selectStmt {
                defer { sqlite3_finalize(selectStmt) }
                sqlite3_bind_int64(selectStmt, 1, cutoffEpoch)
                while sqlite3_step(selectStmt) == SQLITE_ROW {
                    if let text = Self.columnText(selectStmt, index: 0) {
                        idsToDelete.append(text)
                    }
                }
            }

            var deleteStmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "DELETE FROM browsing_memory_entries WHERE visited_at_epoch >= ?1;",
                -1,
                &deleteStmt,
                nil
            ) == SQLITE_OK, let deleteStmt else {
                return 0
            }
            defer { sqlite3_finalize(deleteStmt) }
            sqlite3_bind_int64(deleteStmt, 1, cutoffEpoch)
            guard sqlite3_step(deleteStmt) == SQLITE_DONE else { return 0 }
            let affected = Int(sqlite3_changes(db))

            if self.fts5Enabled {
                for id in idsToDelete {
                    Self.deleteFTSEntryLocked(db: db, entryID: id)
                }
            }
            return affected
        } ?? 0

        if deletedCount > 0 {
            postDidChange()
        }
        return deletedCount
    }

    /// Clears all local browsing memories, FTS5 index rows, and knowledge-graph links.
    @discardableResult
    public func clearAllMemories() -> Int {
        let deletedCount: Int = withDatabaseLocked { db in
            _ = sqlite3_exec(db, "DELETE FROM browsing_memory_links;", nil, nil, nil)
            if self.fts5Enabled {
                _ = sqlite3_exec(db, "DELETE FROM browsing_memory_fts;", nil, nil, nil)
            }
            guard sqlite3_exec(db, "DELETE FROM browsing_memory_entries;", nil, nil, nil) == SQLITE_OK else {
                return 0
            }
            return Int(sqlite3_changes(db))
        } ?? 0

        if deletedCount > 0 {
            postDidChange()
        }
        return deletedCount
    }

    // MARK: - Private SQLite Helpers

    private func withDatabaseLocked<T>(_ body: (OpaquePointer) -> T) -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return nil }
        return body(db)
    }

    private func postDidChange() {
        notificationCenter.post(name: LocalBrowsingMemoryBroadcast.didChangeNotification, object: self)
    }

    private static func enforceRestrictivePermissions(atPath path: String?) {
        guard let path, !path.isEmpty, path != ":memory:" else { return }
        let fm = FileManager.default
        let candidates = [path, "\(path)-wal", "\(path)-shm"]
        for filePath in candidates where fm.fileExists(atPath: filePath) {
            try? fm.setAttributes(
                [.posixPermissions: NSNumber(value: Int16(0o600))],
                ofItemAtPath: filePath
            )
            _ = chmod(filePath, 0o600)
        }
    }

    private static func initializeSchema(db: OpaquePointer) -> Bool {
        let coreDDL = """
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        PRAGMA foreign_keys = ON;

        CREATE TABLE IF NOT EXISTS browsing_memory_entries (
            id TEXT PRIMARY KEY NOT NULL,
            url TEXT NOT NULL UNIQUE,
            origin TEXT NOT NULL,
            title TEXT NOT NULL,
            summary TEXT NOT NULL,
            key_claims_json TEXT NOT NULL,
            token_weights_json TEXT NOT NULL,
            visited_at_epoch INTEGER NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_browsing_memory_entries_visited_at
            ON browsing_memory_entries (visited_at_epoch DESC);

        CREATE INDEX IF NOT EXISTS idx_browsing_memory_entries_origin
            ON browsing_memory_entries (origin);

        CREATE TABLE IF NOT EXISTS browsing_memory_links (
            source_id TEXT NOT NULL,
            target_id TEXT NOT NULL,
            relation_type TEXT NOT NULL CHECK(relation_type IN ('related', 'contradicts')),
            score REAL NOT NULL,
            rationale TEXT NOT NULL,
            PRIMARY KEY (source_id, target_id),
            FOREIGN KEY (source_id) REFERENCES browsing_memory_entries(id) ON DELETE CASCADE,
            FOREIGN KEY (target_id) REFERENCES browsing_memory_entries(id) ON DELETE CASCADE
        );
        """
        _ = sqlite3_exec(db, coreDDL, nil, nil, nil)

        let ftsDDL = """
        CREATE VIRTUAL TABLE IF NOT EXISTS browsing_memory_fts USING fts5(
            entry_id UNINDEXED,
            title,
            summary,
            segmented_tokens,
            tokenize = 'unicode61 remove_diacritics 2'
        );
        """
        return sqlite3_exec(db, ftsDDL, nil, nil, nil) == SQLITE_OK
    }

    private static func bindText(_ stmt: OpaquePointer, index: Int32, value: String) {
        value.withCString { cStr in
            _ = sqlite3_bind_text(stmt, index, cStr, -1, prismSqliteTransient)
        }
    }

    private static func columnText(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard let cPtr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cPtr)
    }

    private static func deleteFTSEntryLocked(db: OpaquePointer, entryID: String) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "DELETE FROM browsing_memory_fts WHERE entry_id = ?1;",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: entryID)
        _ = sqlite3_step(stmt)
    }

    private static func insertFTSEntryLocked(
        db: OpaquePointer,
        entryID: String,
        title: String,
        summary: String,
        segmentedTokens: String
    ) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "INSERT INTO browsing_memory_fts (entry_id, title, summary, segmented_tokens) VALUES (?1, ?2, ?3, ?4);",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: entryID)
        bindText(stmt, index: 2, value: title)
        bindText(stmt, index: 3, value: summary)
        bindText(stmt, index: 4, value: segmentedTokens)
        _ = sqlite3_step(stmt)
    }

    private static func deleteOutgoingLinksLocked(db: OpaquePointer, sourceID: String) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "DELETE FROM browsing_memory_links WHERE source_id = ?1;",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: sourceID)
        _ = sqlite3_step(stmt)
    }

    private static func upsertLinkLocked(db: OpaquePointer, link: LocalBrowsingMemoryLink) {
        let sql = """
        INSERT INTO browsing_memory_links (source_id, target_id, relation_type, score, rationale)
        VALUES (?1, ?2, ?3, ?4, ?5)
        ON CONFLICT(source_id, target_id) DO UPDATE SET
            relation_type = excluded.relation_type,
            score = excluded.score,
            rationale = excluded.rationale;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: link.sourceID)
        bindText(stmt, index: 2, value: link.targetID)
        bindText(stmt, index: 3, value: link.relationType.rawValue)
        sqlite3_bind_double(stmt, 4, link.score)
        bindText(stmt, index: 5, value: link.rationale)
        _ = sqlite3_step(stmt)
    }

    private static func queryFTS5BM25ScoresLocked(
        db: OpaquePointer,
        queryTokens: [String]
    ) -> [String: Double] {
        let uniqueTerms = Array(Set(queryTokens)).sorted().prefix(24)
        guard !uniqueTerms.isEmpty else { return [:] }
        // Escape each token as a quoted FTS5 phrase literal joined by OR to prevent syntax injection.
        let matchExpression = uniqueTerms
            .map { term in
                let escaped = term.replacingOccurrences(of: "\"", with: "\"\"")
                return "\"\(escaped)\""
            }
            .joined(separator: " OR ")

        let sql = """
        SELECT entry_id, bm25(browsing_memory_fts, 0.0, 2.5, 1.0, 1.8) AS rank
        FROM browsing_memory_fts
        WHERE browsing_memory_fts MATCH ?1
        ORDER BY rank ASC
        LIMIT 200;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return [:]
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: matchExpression)

        var scores: [String: Double] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = columnText(stmt, index: 0) else { continue }
            // SQLite FTS5 `bm25()` returns negative values where more-negative means better match.
            let rawRank = sqlite3_column_double(stmt, 1)
            let positiveScore = max(0.0, -rawRank)
            scores[id] = max(scores[id] ?? 0.0, positiveScore)
        }
        return scores
    }

    private static func loadAllEntriesLocked(db: OpaquePointer) -> [LocalBrowsingMemoryEntry] {
        let sql = """
        SELECT id, url, origin, title, summary, key_claims_json, token_weights_json, visited_at_epoch
        FROM browsing_memory_entries
        ORDER BY visited_at_epoch DESC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }

        let decoder = JSONDecoder()
        var entries: [LocalBrowsingMemoryEntry] = []

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = columnText(stmt, index: 0),
                  let url = columnText(stmt, index: 1),
                  let origin = columnText(stmt, index: 2),
                  let title = columnText(stmt, index: 3),
                  let summary = columnText(stmt, index: 4)
            else {
                continue
            }
            let claimsJSON = columnText(stmt, index: 5) ?? "[]"
            let weightsJSON = columnText(stmt, index: 6) ?? "{}"
            let visitedEpoch = sqlite3_column_int64(stmt, 7)

            let claims = claimsJSON.data(using: .utf8).flatMap {
                try? decoder.decode([String].self, from: $0)
            } ?? []
            let weights = weightsJSON.data(using: .utf8).flatMap {
                try? decoder.decode([String: Double].self, from: $0)
            } ?? [:]

            entries.append(
                LocalBrowsingMemoryEntry(
                    id: id,
                    url: url,
                    origin: origin,
                    title: title,
                    summary: summary,
                    keyClaims: claims,
                    tokenWeights: weights,
                    visitedAt: Date(timeIntervalSince1970: TimeInterval(visitedEpoch))
                )
            )
        }
        return entries
    }

    private static func loadAllLinksLocked(db: OpaquePointer) -> [LocalBrowsingMemoryLink] {
        let sql = """
        SELECT source_id, target_id, relation_type, score, rationale
        FROM browsing_memory_links
        ORDER BY score DESC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }

        var links: [LocalBrowsingMemoryLink] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let sourceID = columnText(stmt, index: 0),
                  let targetID = columnText(stmt, index: 1),
                  let rawType = columnText(stmt, index: 2),
                  let relationType = LocalMemoryRelationType(rawValue: rawType),
                  let rationale = columnText(stmt, index: 4)
            else {
                continue
            }
            let score = sqlite3_column_double(stmt, 3)
            links.append(
                LocalBrowsingMemoryLink(
                    sourceID: sourceID,
                    targetID: targetID,
                    relationType: relationType,
                    score: score,
                    rationale: rationale
                )
            )
        }
        return links
    }
}

// MARK: - Bilingual Tokenization, Temporal Parser, Sensitive Filter & Relation Engine

enum MemoryTextEngine {
    private static let secondsPerDay: TimeInterval = 86_400
    private static let maxStoredTokens = 256
    private static let maxKeyClaims = 5
    private static let maxSummaryChars = 280

    private static let asciiQueryStopwords: Set<String> = [
        "a", "an", "and", "are", "about", "article", "articles", "at", "be", "been", "before", "blog",
        "by", "can", "day", "days", "did", "do", "for", "from", "had", "has", "have", "how", "i", "in",
        "into", "is", "it", "last", "month", "months", "of", "on", "or", "page", "pages", "past",
        "post", "read", "recent", "saw", "show", "some", "that", "the", "this", "to", "today", "was",
        "week", "weeks", "were", "what", "when", "where", "which", "with", "yesterday",
    ]

    private static let cjkQueryFillers: [String] = [
        "看過的那篇", "看過那篇", "看過的", "看過", "讀過的", "讀過", "瀏覽過",
        "記得有篇", "那篇講", "那篇關於", "那篇介紹", "那篇", "這篇",
        "有關於", "關於", "講述", "介紹", "提到的", "提到",
        "的文章", "文章", "的網頁", "網頁", "紀錄", "記錄", "歷史", "內容", "東西", "什麼", "哪些", "哪篇", "講",
    ]

    private static let positiveMarkers: [String] = [
        "推薦", "建議使用", "建議採用", "適合", "最佳", "高效", "穩定", "優勢",
        "顯著提升", "安全可靠", "支援", "有效", "值得",
        "recommended", "recommend", "best", "ideal", "faster", "reliable",
        "safe", "advantage", "supported", "effective", "should use",
    ]

    private static let negativeMarkers: [String] = [
        "不建議", "不推薦", "不適合", "不要使用", "避免使用", "切勿", "不可", "不應",
        "並不", "並非", "反對", "過時", "已淘汰", "嚴重風險", "缺點", "劣勢",
        "不支援", "無效", "失敗", "慢", "昂貴",
        "not recommended", "avoid", "do not use", "don't use", "deprecated",
        "slower", "worse", "harmful", "unsafe", "unsupported", "false", "myth",
        "disadvantage", "ineffective",
    ]

    struct NormalizedURL {
        let canonicalURL: String
        let origin: String
    }

    private static let sensitiveURLQueryKeys: Set<String> = [
        "token", "access_token", "id_token", "refresh_token",
        "api_key", "apikey", "key", "secret", "client_secret",
        "password", "passwd", "pwd", "auth", "authorization",
        "bearer", "cookie", "session", "session_id", "sessionid",
        "sid", "jwt", "code", "sig", "signature", "x-api-key",
    ]

    private static let sensitiveURLQueryKeySubstrings: [String] = [
        "token", "secret", "password", "passwd", "cookie", "apikey", "api_key", "session",
    ]

    private static func isSensitiveURLQueryKey(_ rawKey: String) -> Bool {
        let lower = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if sensitiveURLQueryKeys.contains(lower) {
            return true
        }
        return sensitiveURLQueryKeySubstrings.contains(where: { lower.contains($0) })
    }

    static func validateAndNormalizeURL(_ rawURL: String) -> NormalizedURL? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }),
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = components.host?.lowercased(),
              !rawHost.isEmpty
        else {
            return nil
        }

        let host = rawHost.hasSuffix(".") ? String(rawHost.dropLast()) : rawHost
        guard !host.isEmpty else { return nil }

        // Strip embedded credentials (userinfo), URL fragments, and sensitive query parameters
        // before computing deterministic memory IDs or persisting to SQLite.
        components.scheme = scheme
        components.host = host
        components.user = nil
        components.password = nil
        components.fragment = nil

        if let queryItems = components.queryItems {
            let safeItems = queryItems.filter { item in
                let value = item.value ?? ""
                return !isSensitiveURLQueryKey(item.name) && !containsSensitiveSecret(value)
            }
            components.queryItems = safeItems.isEmpty ? nil : safeItems
        }

        let origin = components.port.map { "\(scheme)://\(host):\($0)" } ?? "\(scheme)://\(host)"
        guard let canonical = components.string, !canonical.isEmpty else { return nil }
        return NormalizedURL(canonicalURL: canonical, origin: origin)
    }

    static func stableMemoryID(for canonicalURL: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in canonicalURL.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0100_0000_01b3
        }
        return String(format: "mem-%016llx", hash)
    }

    static func containsSensitiveSecret(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        let secretPrefixes = [
            "bearer ", "authorization:", "cookie:", "set-cookie:",
            "-----begin ", "sk-or-v1-", "sk-ant-", "sk-proj-",
            "ghp_", "gho_", "aiza", "gsk_", "xoxb-", "xoxp-",
        ]
        if secretPrefixes.contains(where: { lower.contains($0) }) {
            return true
        }
        for token in trimmed.split(whereSeparator: { $0.isWhitespace }) {
            let clean = token.trimmingCharacters(in: CharacterSet(charactersIn: "\"',;()[].:"))
            let cleanLower = clean.lowercased()
            if cleanLower.hasPrefix("sk-") && cleanLower.count >= 12 {
                return true
            }
            // Detect standard 3-segment Base64URL JWTs (`eyJ... . eyJ... . ...`).
            if clean.hasPrefix("eyJ") {
                let parts = clean.split(separator: ".", omittingEmptySubsequences: false)
                if parts.count == 3 && parts[0].count >= 8 && parts[1].count >= 8 && parts[2].count >= 8 {
                    return true
                }
            }
        }
        // Detect Luhn-valid 13-19 digit payment card PANs even when space- or hyphen-separated.
        var digits: [Int] = []
        for scalar in trimmed.unicodeScalars {
            if scalar.value >= 48 && scalar.value <= 57 {
                digits.append(Int(scalar.value - 48))
            } else if scalar == " " || scalar == "-" {
                continue
            } else {
                if (13...19).contains(digits.count) && passesLuhn(digits) {
                    return true
                }
                digits.removeAll(keepingCapacity: true)
            }
        }
        return (13...19).contains(digits.count) && passesLuhn(digits)
    }

    /// Filters raw page text down to exclusively non-secret sentences before building
    /// `summary`, `keyClaims`, `tokenWeights`, FTS5 inverted tokens, or graph links.
    static func sanitizeContentForIndexing(_ rawContent: String) -> String {
        let safeSentences = splitSentences(rawContent)
        if !safeSentences.isEmpty {
            return safeSentences.joined(separator: " ")
        }
        return sanitizeSnippet(rawContent) ?? ""
    }

    private static func passesLuhn(_ digits: [Int]) -> Bool {
        var sum = 0
        var shouldDouble = false
        for digit in digits.reversed() {
            var value = digit
            if shouldDouble {
                value *= 2
                if value > 9 { value -= 9 }
            }
            sum += value
            shouldDouble.toggle()
        }
        return sum.isMultiple(of: 10)
    }

    static func sanitizeSnippet(_ raw: String) -> String? {
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty, !containsSensitiveSecret(collapsed) else {
            return nil
        }
        return collapsed
    }

    private static func isCJK(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x3040...0x309F, 0x30A0...0x30FF:
            return true
        default:
            return false
        }
    }

    private static func isCJKStopChar(_ ch: Character) -> Bool {
        switch ch {
        case "的", "了", "在", "是", "我", "有", "和", "就", "人", "都", "也", "很", "到",
             "說", "要", "去", "你", "會", "著", "那", "這", "與", "及", "於", "把",
             "被", "讓", "嗎", "呢", "吧", "啊", "之":
            return true
        default:
            return false
        }
    }

    private static func stemASCII(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.count >= 5 && lower.hasSuffix("ies") {
            return String(lower.dropLast(3)) + "y"
        }
        if lower.count >= 6 && lower.hasSuffix("ing") {
            let base = String(lower.dropLast(3))
            if base.count >= 3 { return base }
        }
        if lower.count >= 5 && lower.hasSuffix("ed") {
            let base = String(lower.dropLast(2))
            if base.count >= 3 { return base }
        }
        if lower.count >= 5 && (lower.hasSuffix("sses") || lower.hasSuffix("xes") || lower.hasSuffix("ches") || lower.hasSuffix("shes")) {
            return String(lower.dropLast(2))
        }
        if lower.count >= 4 && lower.hasSuffix("s") && !lower.hasSuffix("ss") && !lower.hasSuffix("us") && !lower.hasSuffix("is") {
            return String(lower.dropLast())
        }
        return lower
    }

    static func tokenizeBilingual(_ text: String, filterQueryStopwords: Bool) -> [String] {
        var tokens: [String] = []
        var asciiBuf = ""
        var cjkBuf: [Character] = []

        func flushASCII() {
            guard !asciiBuf.isEmpty else { return }
            let lower = asciiBuf.lowercased()
            asciiBuf.removeAll(keepingCapacity: true)
            let allDigits = lower.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
            guard lower.count >= 2 || allDigits else { return }
            if filterQueryStopwords && asciiQueryStopwords.contains(lower) { return }
            let stemmed = stemASCII(lower)
            if filterQueryStopwords && asciiQueryStopwords.contains(stemmed) { return }
            if !stemmed.isEmpty {
                tokens.append(stemmed)
            }
        }

        func flushCJK() {
            guard !cjkBuf.isEmpty else { return }
            let chars = cjkBuf
            cjkBuf.removeAll(keepingCapacity: true)
            if chars.count == 1 {
                if !filterQueryStopwords || !isCJKStopChar(chars[0]) {
                    tokens.append(String(chars[0]))
                }
                return
            }
            for i in 0..<(chars.count - 1) {
                if filterQueryStopwords && isCJKStopChar(chars[i]) && isCJKStopChar(chars[i + 1]) {
                    continue
                }
                tokens.append(String([chars[i], chars[i + 1]]))
            }
        }

        for ch in text {
            if let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 {
                let v = scalar.value
                let isASCIIAlnum = (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
                if isASCIIAlnum {
                    flushCJK()
                    asciiBuf.append(ch)
                } else if isCJK(scalar) {
                    flushASCII()
                    if filterQueryStopwords && isCJKStopChar(ch) {
                        flushCJK()
                    } else {
                        cjkBuf.append(ch)
                    }
                } else {
                    flushASCII()
                    flushCJK()
                }
            } else {
                flushASCII()
                flushCJK()
            }
        }
        flushASCII()
        flushCJK()
        return tokens
    }

    private static func parseNumber(_ token: String) -> Int? {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if let n = Int(trimmed), n > 0 { return n }
        let table: [String: Int] = [
            "一": 1, "二": 2, "兩": 2, "两": 2, "三": 3, "四": 4, "五": 5,
            "六": 6, "七": 7, "八": 8, "九": 9, "十": 10, "十四": 14, "十五": 15, "二十": 20, "三十": 30,
        ]
        return table[trimmed]
    }

    static func parseTemporalQuery(
        _ rawQuery: String,
        referenceDate: Date
    ) -> (window: LocalMemoryTemporalWindow?, semanticQuery: String) {
        var cleaned = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        var resolvedWindow: LocalMemoryTemporalWindow?

        // 1. Dynamic CJK windows ("最近 3 天", "過去兩週", "5 天前").
        let dynamicPrefixes = ["最近", "過去", "过去", "近"]
        let dynamicUnits: [(String, Int, String)] = [
            ("天內", 1, "天"), ("天内", 1, "天"), ("天", 1, "天"), ("日", 1, "天"),
            ("週內", 7, "週"), ("周内", 7, "週"), ("週", 7, "週"), ("周", 7, "週"),
        ]
        outerPrefix: for prefix in dynamicPrefixes {
            if let prefixRange = cleaned.range(of: prefix) {
                let tail = String(cleaned[prefixRange.upperBound...])
                for (unit, mult, labelUnit) in dynamicUnits {
                    if let unitRange = tail.range(of: unit) {
                        let numPart = String(tail[..<unitRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                        if !numPart.isEmpty, numPart.count <= 4, let n = parseNumber(numPart) {
                            let clamped = min(max(n, 1), 365)
                            let fullPhrase = prefix + String(tail[..<unitRange.upperBound])
                            cleaned = cleaned.replacingOccurrences(of: fullPhrase, with: " ")
                            let span = TimeInterval(clamped * mult) * secondsPerDay
                            resolvedWindow = LocalMemoryTemporalWindow(
                                startDate: referenceDate.addingTimeInterval(-span),
                                endDate: referenceDate.addingTimeInterval(60),
                                label: "最近 \(clamped) \(labelUnit)"
                            )
                            break outerPrefix
                        }
                    }
                }
            }
        }

        if resolvedWindow == nil {
            for suffix in ["天前", "日前"] {
                if let suffixRange = cleaned.range(of: suffix) {
                    let before = String(cleaned[..<suffixRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                    var numStr = ""
                    for ch in before.reversed() {
                        if ch.isNumber || "一二兩两三四五六七八九十".contains(ch) {
                            numStr.insert(ch, at: numStr.startIndex)
                        } else {
                            break
                        }
                    }
                    if let n = parseNumber(numStr) {
                        let clamped = min(max(n, 1), 365)
                        cleaned = cleaned.replacingOccurrences(of: numStr + suffix, with: " ")
                        let target = referenceDate.addingTimeInterval(-TimeInterval(clamped) * secondsPerDay)
                        resolvedWindow = LocalMemoryTemporalWindow(
                            startDate: target.addingTimeInterval(-2 * secondsPerDay),
                            endDate: target.addingTimeInterval(2 * secondsPerDay),
                            label: "\(clamped) 天前"
                        )
                        break
                    }
                }
            }
        }

        // 2. Dynamic English windows ("last 5 days", "past 2 weeks").
        if resolvedWindow == nil {
            let lower = cleaned.lowercased()
            let pattern = #"\b(?:last|past)\s+(\d{1,3})\s+(day|days|week|weeks|month|months)\b"#
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
               let numRange = Range(match.range(at: 1), in: lower),
               let unitRange = Range(match.range(at: 2), in: lower),
               let fullRange = Range(match.range, in: lower),
               let n = Int(lower[numRange]), n > 0
            {
                let unit = String(lower[unitRange])
                let mult: Int
                switch unit {
                case "week", "weeks": mult = 7
                case "month", "months": mult = 30
                default: mult = 1
                }
                let clamped = min(max(n, 1), 365)
                let span = TimeInterval(clamped * mult) * secondsPerDay
                resolvedWindow = LocalMemoryTemporalWindow(
                    startDate: referenceDate.addingTimeInterval(-span),
                    endDate: referenceDate.addingTimeInterval(60),
                    label: "last \(clamped) \(unit)"
                )
                let matchedStr = String(lower[fullRange])
                cleaned = cleaned.replacingOccurrences(
                    of: matchedStr,
                    with: " ",
                    options: .caseInsensitive
                )
            }
        }

        // 3. Static CJK temporal keywords.
        if resolvedWindow == nil {
            let cjkRules: [(String, TimeInterval, TimeInterval, String)] = [
                ("前天", 3 * secondsPerDay, secondsPerDay, "前天"),
                ("昨天", 2 * secondsPerDay, 6 * 3600, "昨天"),
                ("昨日", 2 * secondsPerDay, 6 * 3600, "昨天"),
                ("今天", secondsPerDay, -60, "今天"),
                ("今日", secondsPerDay, -60, "今天"),
                ("上個星期", 14 * secondsPerDay, 3 * secondsPerDay, "上週"),
                ("上個禮拜", 14 * secondsPerDay, 3 * secondsPerDay, "上週"),
                ("上星期", 14 * secondsPerDay, 3 * secondsPerDay, "上週"),
                ("上禮拜", 14 * secondsPerDay, 3 * secondsPerDay, "上週"),
                ("上週", 14 * secondsPerDay, 3 * secondsPerDay, "上週"),
                ("上周", 14 * secondsPerDay, 3 * secondsPerDay, "上週"),
                ("這星期", 7 * secondsPerDay, -60, "本週"),
                ("本週", 7 * secondsPerDay, -60, "本週"),
                ("本周", 7 * secondsPerDay, -60, "本週"),
                ("這週", 7 * secondsPerDay, -60, "本週"),
                ("上個月", 62 * secondsPerDay, 15 * secondsPerDay, "上個月"),
                ("上个月", 62 * secondsPerDay, 15 * secondsPerDay, "上個月"),
                ("上月", 62 * secondsPerDay, 15 * secondsPerDay, "上個月"),
                ("這個月", 31 * secondsPerDay, -60, "本月"),
                ("本月", 31 * secondsPerDay, -60, "本月"),
            ]
            for (phrase, startAgo, endAgo, label) in cjkRules {
                if cleaned.contains(phrase) {
                    cleaned = cleaned.replacingOccurrences(of: phrase, with: " ")
                    resolvedWindow = LocalMemoryTemporalWindow(
                        startDate: referenceDate.addingTimeInterval(-startAgo),
                        endDate: referenceDate.addingTimeInterval(-endAgo),
                        label: label
                    )
                    break
                }
            }
        }

        // 4. Static English temporal keywords.
        if resolvedWindow == nil {
            let enRules: [(String, TimeInterval, TimeInterval, String)] = [
                ("day before yesterday", 3 * secondsPerDay, secondsPerDay, "2 days ago"),
                ("yesterday", 2 * secondsPerDay, 6 * 3600, "yesterday"),
                ("today", secondsPerDay, -60, "today"),
                ("last week", 14 * secondsPerDay, 3 * secondsPerDay, "last week"),
                ("this week", 7 * secondsPerDay, -60, "this week"),
                ("last month", 62 * secondsPerDay, 15 * secondsPerDay, "last month"),
                ("this month", 31 * secondsPerDay, -60, "this month"),
            ]
            for (phrase, startAgo, endAgo, label) in enRules {
                if cleaned.range(of: phrase, options: .caseInsensitive) != nil {
                    cleaned = cleaned.replacingOccurrences(of: phrase, with: " ", options: .caseInsensitive)
                    resolvedWindow = LocalMemoryTemporalWindow(
                        startDate: referenceDate.addingTimeInterval(-startAgo),
                        endDate: referenceDate.addingTimeInterval(-endAgo),
                        label: label
                    )
                    break
                }
            }
        }

        for filler in cjkQueryFillers where cleaned.contains(filler) {
            cleaned = cleaned.replacingOccurrences(of: filler, with: " ")
        }

        let normalized = cleaned
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return (resolvedWindow, normalized)
    }

    static func splitSentences(_ content: String) -> [String] {
        var sentences: [String] = []
        var current = ""
        let chars = Array(content)

        for idx in chars.indices {
            let ch = chars[idx]
            if ch == "。" || ch == "！" || ch == "？" || ch == "\n" || ch == "\r" || ch == ";" || ch == "；" {
                if let clean = sanitizeSnippet(current), clean.count >= 6 {
                    sentences.append(clean)
                }
                current.removeAll(keepingCapacity: true)
            } else if ch == "." || ch == "!" || ch == "?" {
                let prevIsDigit = idx > 0 && chars[idx - 1].isNumber
                let nextIsDigit = idx + 1 < chars.count && chars[idx + 1].isNumber
                let nextIsBoundary = idx + 1 == chars.count || chars[idx + 1].isWhitespace
                if ch == "." && prevIsDigit && nextIsDigit {
                    current.append(ch)
                } else if nextIsBoundary {
                    if let clean = sanitizeSnippet(current), clean.count >= 6 {
                        sentences.append(clean)
                    }
                    current.removeAll(keepingCapacity: true)
                } else {
                    current.append(ch)
                }
            } else {
                current.append(ch)
            }
        }
        if let clean = sanitizeSnippet(current), clean.count >= 6 {
            sentences.append(clean)
        }
        return sentences
    }

    static func truncate(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        return String(text.prefix(max(1, maxChars - 1))) + "…"
    }

    static func extractSummaryAndClaims(title: String, content: String) -> (summary: String, claims: [String]) {
        let sentences = splitSentences(content)
        let titleTokens = Set(tokenizeBilingual(title, filterQueryStopwords: true))

        var scored: [(index: Int, score: Double, text: String)] = sentences.enumerated().map { idx, sentence in
            var score = idx < 2 ? 1.2 : 0.5
            if sentence.contains(where: { $0.isNumber }) {
                score += 1.4
            }
            let lower = sentence.lowercased()
            if positiveMarkers.contains(where: { lower.contains($0) })
                || negativeMarkers.contains(where: { lower.contains($0) })
            {
                score += 0.9
            }
            let overlap = tokenizeBilingual(sentence, filterQueryStopwords: true)
                .filter { titleTokens.contains($0) }
                .count
            score += min(4.0, Double(overlap)) * 0.45
            return (idx, score, truncate(sentence, maxChars: 180))
        }

        scored.sort { lhs, rhs in
            if abs(lhs.score - rhs.score) > 1e-6 { return lhs.score > rhs.score }
            return lhs.index < rhs.index
        }

        var seen = Set<String>()
        var claims: [String] = []
        for item in scored where seen.insert(item.text).inserted {
            claims.append(item.text)
            if claims.count >= maxKeyClaims { break }
        }

        let summary: String
        if !sentences.isEmpty {
            summary = truncate(sentences.prefix(3).joined(separator: " "), maxChars: maxSummaryChars)
        } else if let cleanContent = sanitizeSnippet(content) {
            summary = truncate(cleanContent, maxChars: maxSummaryChars)
        } else {
            summary = truncate(title, maxChars: maxSummaryChars)
        }
        return (summary, claims)
    }

    static func buildSparseTokenWeights(title: String, content: String) -> [String: Double] {
        var counts: [String: Double] = [:]
        for tok in tokenizeBilingual(title, filterQueryStopwords: false) {
            counts[tok, default: 0.0] += 2.2
        }
        for tok in tokenizeBilingual(content, filterQueryStopwords: false) {
            counts[tok, default: 0.0] += 1.0
        }
        guard !counts.isEmpty else { return [:] }

        var weighted = counts.map { (token: $0.key, weight: 1.0 + log($0.value)) }
        weighted.sort { lhs, rhs in
            if abs(lhs.weight - rhs.weight) > 1e-6 { return lhs.weight > rhs.weight }
            return lhs.token < rhs.token
        }
        if weighted.count > maxStoredTokens {
            weighted = Array(weighted.prefix(maxStoredTokens))
        }

        let norm = max(1e-6, sqrt(weighted.reduce(0.0) { $0 + $1.weight * $1.weight }))
        var result: [String: Double] = [:]
        result.reserveCapacity(weighted.count)
        for item in weighted {
            result[item.token] = (item.weight / norm * 10_000.0).rounded() / 10_000.0
        }
        return result
    }

    static func buildFTSTokenStream(
        title: String,
        summary: String,
        claims: [String],
        weights: [String: Double]
    ) -> String {
        var tokens = tokenizeBilingual(title, filterQueryStopwords: false)
        tokens.append(contentsOf: tokenizeBilingual(summary, filterQueryStopwords: false))
        for claim in claims {
            tokens.append(contentsOf: tokenizeBilingual(claim, filterQueryStopwords: false))
        }
        tokens.append(contentsOf: weights.keys)
        return tokens.joined(separator: " ")
    }

    static func cosineSimilarity(
        _ a: [String: Double],
        _ b: [String: Double],
        idf: [String: Double]? = nil
    ) -> (score: Double, sharedTerms: [String]) {
        guard !a.isEmpty, !b.isEmpty else { return (0.0, []) }
        var dot = 0.0
        var normA = 0.0
        var normB = 0.0
        var shared: [(String, Double)] = []

        for (token, wa) in a {
            let wIdf = idf?[token] ?? 1.0
            let effA = wa * wIdf
            normA += effA * effA
            if let wb = b[token] {
                let effB = wb * wIdf
                let contrib = effA * effB
                dot += contrib
                shared.append((token, contrib))
            }
        }
        for (token, wb) in b {
            let wIdf = idf?[token] ?? 1.0
            let effB = wb * wIdf
            normB += effB * effB
        }

        let denom = sqrt(normA) * sqrt(normB)
        guard denom > 1e-6 else { return (0.0, []) }

        shared.sort { lhs, rhs in
            if abs(lhs.1 - rhs.1) > 1e-6 { return lhs.1 > rhs.1 }
            return lhs.0 < rhs.0
        }
        let topTerms = Array(shared.prefix(6).map(\.0))
        return (min(1.0, max(0.0, dot / denom)), topTerms)
    }

    private struct NumericFact {
        let value: Double
        let unitGroup: String
        let display: String
        let contextTokens: Set<String>
    }

    private static func parseUnitGroup(_ rawUnit: String) -> (group: String, scale: Double, canonical: String)? {
        switch rawUnit.lowercased() {
        case "kb": return ("memory_bytes", 1.0 / 1024.0, "KB")
        case "mb", "mib": return ("memory_bytes", 1.0, "MB")
        case "gb", "gib": return ("memory_bytes", 1024.0, "GB")
        case "ms", "毫秒": return ("duration_ms", 1.0, "ms")
        case "s", "sec", "secs", "秒": return ("duration_ms", 1000.0, "s")
        case "%": return ("percent", 1.0, "%")
        case "usd", "美元", "元": return ("currency", 1.0, "USD")
        case "x", "倍": return ("multiplier", 1.0, "x")
        default: return nil
        }
    }

    private static func extractNumericFacts(_ text: String) -> [NumericFact] {
        var facts: [NumericFact] = []
        for sentence in splitSentences(text) {
            let context = Set(tokenizeBilingual(sentence, filterQueryStopwords: true))
            let chars = Array(sentence)
            var i = 0
            while i < chars.count {
                let isDollar = chars[i] == "$" && i + 1 < chars.count && chars[i + 1].isNumber
                if isDollar || (chars[i].isASCII && chars[i].isNumber) {
                    if isDollar { i += 1 }
                    let start = i
                    while i < chars.count && ((chars[i].isASCII && chars[i].isNumber) || chars[i] == ".") {
                        i += 1
                    }
                    let numStr = String(chars[start..<i])
                    guard let num = Double(numStr) else { continue }

                    while i < chars.count && chars[i] == " " { i += 1 }
                    let unitStart = i
                    while i < chars.count && (
                        (chars[i].isASCII && chars[i].isLetter)
                        || chars[i] == "%"
                        || "秒倍元毫美".contains(chars[i])
                    ) {
                        i += 1
                    }
                    let unitRaw = String(chars[unitStart..<i])

                    if isDollar {
                        facts.append(
                            NumericFact(
                                value: num,
                                unitGroup: "currency",
                                display: "$\(numStr)",
                                contextTokens: context
                            )
                        )
                    } else if let parsed = parseUnitGroup(unitRaw) {
                        facts.append(
                            NumericFact(
                                value: num * parsed.scale,
                                unitGroup: parsed.group,
                                display: "\(numStr) \(parsed.canonical)",
                                contextTokens: context
                            )
                        )
                    }
                } else {
                    i += 1
                }
            }
        }
        return facts
    }

    private static func polarityScore(_ text: String) -> Int {
        let lower = text.lowercased()
        let neg = negativeMarkers.filter { lower.contains($0) }.count
        let pos = positiveMarkers.filter { lower.contains($0) }.count
        if neg > 0 && neg >= pos {
            return -neg
        } else if pos > neg {
            return pos - neg
        }
        return 0
    }

    static func evaluateRelation(
        currentTitle: String,
        currentContent: String,
        currentWeights: [String: Double],
        candidate: LocalBrowsingMemoryEntry
    ) -> (type: LocalMemoryRelationType, score: Double, rationale: String, sharedTerms: [String])? {
        let simResult = cosineSimilarity(currentWeights, candidate.tokenWeights)
        let sim = simResult.score
        let shared = simResult.sharedTerms
        guard sim >= 0.14 || shared.count >= 2 else { return nil }

        let currentText = "\(currentTitle)\n\(currentContent)"
        let candidateText = "\(candidate.title)\n\(candidate.summary)\n\(candidate.keyClaims.joined(separator: " "))"

        // 1. Numeric / specification divergence check.
        let curFacts = extractNumericFacts(currentText)
        let oldFacts = extractNumericFacts(candidateText)
        for cur in curFacts {
            for old in oldFacts where cur.unitGroup == old.unitGroup {
                let diff = abs(cur.value - old.value)
                let baseline = max(1e-6, max(abs(cur.value), abs(old.value)))
                guard diff / baseline >= 0.15 else { continue }
                let overlap = cur.contextTokens.intersection(old.contextTokens).count
                if overlap >= 1 || sim >= 0.22 {
                    let rationale = "數據差異：目前頁面提及 \(cur.display)，過往閱讀「\(truncate(candidate.title, maxChars: 28))」記載為 \(old.display)"
                    return (.contradicts, min(1.0, sim + 0.25), rationale, shared)
                }
            }
        }

        // 2. Opposing stance / polarity check.
        let curPol = polarityScore(currentText)
        let oldPol = polarityScore(candidateText)
        if (sim >= 0.20 || shared.count >= 3) && (curPol * oldPol < 0) {
            let rationale = "觀點差異：與過往閱讀「\(truncate(candidate.title, maxChars: 30))」對同一主題的建議立場相反"
            return (.contradicts, min(1.0, sim + 0.20), rationale, shared)
        }

        // 3. Topical relation.
        if sim >= 0.20 || (sim >= 0.15 && shared.count >= 3) {
            let preview = shared.prefix(3).joined(separator: "、")
            let rationale = preview.isEmpty
                ? "與過往閱讀「\(truncate(candidate.title, maxChars: 30))」主題相關"
                : "共同主題：\(preview)"
            return (.related, sim, rationale, shared)
        }

        return nil
    }

    static func pickBestSnippet(
        entry: LocalBrowsingMemoryEntry,
        queryTokens: Set<String>
    ) -> String {
        guard !queryTokens.isEmpty else { return entry.summary }
        var bestText = entry.summary
        var bestHits = 0
        for claim in entry.keyClaims {
            let hits = tokenizeBilingual(claim, filterQueryStopwords: true)
                .filter { queryTokens.contains($0) }
                .count
            if hits > bestHits {
                bestHits = hits
                bestText = claim
            }
        }
        return bestText
    }
}
