import AppKit
import Foundation
import PrismAppCore
import PrismCoreService
import SwiftUI
import Testing

// ============================================================================
// Project Prism for macOS — Local-First Browsing Memory & Semantic History Tests
// ============================================================================

@Suite("Local-First Browsing Memory & Semantic History")
struct LocalBrowsingMemoryTests {

    // MARK: - 1. Chinese & English Natural-Language Temporal Recall + FTS5

    @Test("Chinese natural-language temporal query recalls Cloudflare Workers memory article from last week")
    func chineseTemporalRecallAndFTS5HybridSearch() throws {
        let store = LocalBrowsingMemoryStore(storageURL: nil)
        #expect(store.isFTS5Enabled == true)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let sevenDaysAgo = now.addingTimeInterval(-7 * 86_400)
        let fortyFiveDaysAgo = now.addingTimeInterval(-45 * 86_400)
        let sixDaysAgo = now.addingTimeInterval(-6 * 86_400)

        let target = try #require(
            store.indexVisitedPage(
                url: "https://blog.cloudflare.com/workers-memory-limits",
                title: "Cloudflare Workers 記憶體限制與 Isolate 運作機制",
                content: "每個 Cloudflare Workers Isolate 預設記憶體上限為 128 MB。當處理大型資料超過記憶體限制時會觸發 OOM 終止請求，建議以串流方式處理。",
                isIncognito: false,
                visitedAt: sevenDaysAgo
            )
        )

        // Old article outside "上週" window
        _ = store.indexVisitedPage(
            url: "https://archive.example.com/old-workers-memory",
            title: "Cloudflare Workers 早期記憶體限制回顧",
            content: "兩個月前發表的 Cloudflare Workers 記憶體限制舊紀錄。",
            isIncognito: false,
            visitedAt: fortyFiveDaysAgo
        )

        // Unrelated page inside "上週" window
        _ = store.indexVisitedPage(
            url: "https://coffee.example.com/pour-over",
            title: "手沖咖啡水溫與研磨度參數",
            content: "淺焙豆建議 92 度水溫沖煮兩分鐘。",
            isIncognito: false,
            visitedAt: sixDaysAgo
        )

        let hits = store.semanticSearch(
            query: "上週看過那篇講 Cloudflare Workers 記憶體限制的文章",
            limit: 5,
            referenceDate: now
        )
        #expect(hits.count == 1)
        #expect(hits.first?.entry.id == target.id)
        #expect(hits.first?.entry.url == "https://blog.cloudflare.com/workers-memory-limits")
        #expect(hits.first?.parsedTimeRangeLabel == "上週")
        #expect(hits.first?.matchedSnippet.contains("128 MB") == true)
        #expect((hits.first?.score ?? 0) > 0.3)

        // English natural-language temporal recall ("last week")
        let englishHits = store.semanticSearch(
            query: "last week article about cloudflare workers memory",
            limit: 5,
            referenceDate: now
        )
        #expect(englishHits.first?.entry.id == target.id)
        #expect(englishHits.first?.parsedTimeRangeLabel == "last week")
    }

    // MARK: - 2. Related Topic & Claim/Stance Contradiction Detection

    @Test("Detects related readings, numeric divergence contradictions, and opposing stance contradictions")
    func detectsRelatedAndConflictingMemories() throws {
        let store = LocalBrowsingMemoryStore(storageURL: nil)
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let baseline = try #require(
            store.indexVisitedPage(
                url: "https://docs.example.com/workers-memory-2024",
                title: "Cloudflare Workers 記憶體配置與邊緣快取指南",
                content: "Cloudflare Workers 每個 isolate 的記憶體上限固定為 128 MB，強烈推薦在邊緣節點使用快取以降低延遲。",
                isIncognito: false,
                visitedAt: now.addingTimeInterval(-5 * 86_400)
            )
        )

        // A. Numeric divergence (512 MB vs 128 MB) -> `.contradicts`
        let numericHints = store.findRelatedAndConflictingMemories(
            forURL: "https://news.example.com/workers-2026-spec",
            title: "Cloudflare Workers 記憶體上限調整公告",
            content: "最新規格顯示 Cloudflare Workers 單一 isolate 記憶體上限已提高至 512 MB。",
            isIncognito: false
        )
        #expect(!numericHints.isEmpty)
        #expect(numericHints.first?.targetEntry.id == baseline.id)
        #expect(numericHints.first?.relationType == .contradicts)
        #expect(numericHints.first?.rationale.contains("512 MB") == true)
        #expect(numericHints.first?.rationale.contains("128 MB") == true)

        // B. Opposing recommendation stance ("不建議使用" vs "強烈推薦") -> `.contradicts`
        let stanceHints = store.findRelatedAndConflictingMemories(
            forURL: "https://opinion.example.com/workers-cache-risk",
            title: "Cloudflare Workers 邊緣快取實測檢討",
            content: "針對個人化動態回應，我們不建議使用 Cloudflare Workers 邊緣快取，應避免使用此過時模式。",
            isIncognito: false
        )
        #expect(!stanceHints.isEmpty)
        #expect(stanceHints.first?.targetEntry.id == baseline.id)
        #expect(stanceHints.first?.relationType == .contradicts)

        // C. Closely related topic without conflict -> `.related`
        let relatedHints = store.findRelatedAndConflictingMemories(
            forURL: "https://guide.example.com/workers-tuning",
            title: "Cloudflare Workers 記憶體與邊緣快取效能最佳化",
            content: "在 Cloudflare Workers isolate 中搭配邊緣快取可維持穩定低延遲與高效能。",
            isIncognito: false
        )
        #expect(!relatedHints.isEmpty)
        #expect(relatedHints.first?.targetEntry.id == baseline.id)
        #expect(relatedHints.first?.relationType == .related)

        // Indexing the conflicting article also persists a graph edge in `browsing_memory_links`.
        _ = store.indexVisitedPage(
            url: "https://news.example.com/workers-2026-spec",
            title: "Cloudflare Workers 記憶體上限調整公告",
            content: "最新規格顯示 Cloudflare Workers 單一 isolate 記憶體上限已提高至 512 MB。",
            isIncognito: false,
            visitedAt: now
        )
        let links = store.listLinks()
        #expect(links.contains { $0.targetID == baseline.id && $0.relationType == .contradicts })
    }

    // MARK: - 3. Incognito Mode & Non-HTTP Scheme 0-Write Invariants

    @Test("Incognito tabs and non-HTTP(S) schemes write strictly 0 entries")
    func incognitoAndNonHttpSchemesWriteZeroEntries() {
        let store = LocalBrowsingMemoryStore(storageURL: nil)

        #expect(
            store.indexVisitedPage(
                url: "https://example.com/private-research",
                title: "Incognito Research",
                content: "Private session notes that must never hit local memory.",
                isIncognito: true
            ) == nil
        )
        #expect(
            store.indexVisitedPage(
                url: "prism://settings/security",
                title: "Settings",
                content: "Internal browser page",
                isIncognito: false
            ) == nil
        )
        #expect(
            store.indexVisitedPage(
                url: "file:///Users/user/Desktop/secret.txt",
                title: "Local File",
                content: "Local filesystem file must never be indexed",
                isIncognito: false
            ) == nil
        )
        #expect(
            store.indexVisitedPage(
                url: "javascript:alert(1)",
                title: "JS",
                content: "Script scheme rejected",
                isIncognito: false
            ) == nil
        )

        #expect(store.totalEntryCount() == 0)

        // Incognito tabs must also receive zero proactive relation hints.
        _ = store.indexVisitedPage(
            url: "https://docs.swift.org/concurrency",
            title: "Swift 6 Concurrency Guide",
            content: "Sendable and actor isolation prevent data races at compile time.",
            isIncognito: false
        )
        let incognitoHints = store.findRelatedAndConflictingMemories(
            forURL: "https://example.com/swift-concurrency",
            title: "Swift 6 Concurrency Guide",
            content: "Sendable and actor isolation prevent data races.",
            isIncognito: true
        )
        #expect(incognitoHints.isEmpty)
    }

    // MARK: - 4. Zero-AI Banking / Medical / Vault / Tax Domain 0-Index Invariant

    @Test("Zero-AI banking, healthcare, password vault, and tax domains are strictly 0-indexed and 0-queried")
    func zeroAiDomainsStrictlyZeroIndexed() {
        let store = LocalBrowsingMemoryStore(storageURL: nil)

        let forbiddenURLs = [
            "https://secure.chase.com/web/auth/dashboard",
            "https://www.esunbank.com.tw/personal/account",
            "https://www.cathaybk.com.tw/cathaybk/personal/",
            "https://mychart.org/patient/lab-results",
            "https://www.nhi.gov.tw/ch/np-2500-1.html",
            "https://vault.bitwarden.com/#/vault",
            "https://my.1password.com/vaults",
            "https://www.etax.nat.gov.tw/etwmain/",
            "https://dashboard.stripe.com/dashboard/payments",
        ]

        for url in forbiddenURLs {
            let indexed = store.indexVisitedPage(
                url: url,
                title: "Sensitive Cloudflare Financial Medical Page",
                content: "Cloudflare Workers memory 128 MB sensitive account details.",
                isIncognito: false
            )
            #expect(indexed == nil, "Zero-AI domain must never be indexed: \(url)")
        }
        #expect(store.totalEntryCount() == 0)

        // Seed one non-sensitive article, then verify Zero-AI active page never triggers relation hints.
        _ = store.indexVisitedPage(
            url: "https://blog.cloudflare.com/workers-memory",
            title: "Cloudflare Workers 記憶體限制",
            content: "Cloudflare Workers 預設記憶體上限為 128 MB。",
            isIncognito: false
        )
        let zeroAiHints = store.findRelatedAndConflictingMemories(
            forURL: "https://secure.chase.com/accounts/statement",
            title: "Cloudflare Workers 記憶體限制",
            content: "Cloudflare Workers 記憶體上限 512 MB",
            isIncognito: false
        )
        #expect(zeroAiHints.isEmpty)
    }

    // MARK: - 5. 0600 File Permissions, Persistence Across Reopen & Secret Redaction

    @Test("Persists SQLite database with strict 0600 POSIX permissions and strips secret tokens")
    func enforces0600PermissionsReopenPersistenceAndSecretRedaction() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-memory-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("browsing_memory.sqlite3")

        do {
            let store = LocalBrowsingMemoryStore(storageURL: dbURL)
            let saved = try #require(
                store.indexVisitedPage(
                    url: "https://sqlite.org/fts5.html",
                    title: "SQLite FTS5 Full-Text Search",
                    content: "SQLite FTS5 provides fast BM25 ranking locally. Never store sk-or-v1-secret-token-123456 or 4532 0151 1283 0366 here.",
                    isIncognito: false
                )
            )
            #expect(!saved.summary.contains("sk-or-v1"))
            #expect(!saved.summary.contains("4532"))
            #expect(saved.keyClaims.allSatisfy { !$0.contains("sk-or-v1") && !$0.contains("4532") })

            let attrs = try FileManager.default.attributesOfItem(atPath: dbURL.path)
            let posixPerm = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
            #expect((posixPerm & 0o777) == 0o600)
        }

        // Reopen from disk and confirm persistence + search + delete + clear.
        do {
            let reopened = LocalBrowsingMemoryStore(storageURL: dbURL)
            #expect(reopened.totalEntryCount() == 1)

            let hits = reopened.semanticSearch(query: "SQLite FTS5 BM25", limit: 5)
            #expect(hits.count == 1)
            #expect(hits.first?.entry.url == "https://sqlite.org/fts5.html")

            let removed = reopened.deleteMemory(url: "https://sqlite.org/fts5.html")
            #expect(removed == true)
            #expect(reopened.totalEntryCount() == 0)

            let now = Date()
            _ = reopened.indexVisitedPage(
                url: "https://example.com/recent-a",
                title: "Recent Article A",
                content: "Rust memory safety with zero garbage collection.",
                isIncognito: false,
                visitedAt: now
            )
            _ = reopened.indexVisitedPage(
                url: "https://example.com/older-b",
                title: "Older Article B",
                content: "AppKit NSWindow layout sizing options.",
                isIncognito: false,
                visitedAt: now.addingTimeInterval(-10 * 86_400)
            )
            #expect(reopened.totalEntryCount() == 2)

            let clearedRecent = reopened.deleteMemories(since: now.addingTimeInterval(-3600))
            #expect(clearedRecent == 1)
            #expect(reopened.totalEntryCount() == 1)

            let clearedAll = reopened.clearAllMemories()
            #expect(clearedAll == 1)
            #expect(reopened.totalEntryCount() == 0)
        }
    }

    // MARK: - 6. MemorySafeHostingView Non-Expanding Window Invariant

    @Test("MemorySafeHostingView enforces empty sizingOptions and noIntrinsicMetric for embedded memory views")
    @MainActor
    func memorySafeHostingViewNeverInflatesHostWindow() {
        _ = NSApplication.shared
        let store = LocalBrowsingMemoryStore(storageURL: nil)

        let searchHost = MemorySafeHostingView(
            rootView: SemanticHistorySearchSection(store: store, onOpenURL: { _ in })
        )
        #expect(searchHost.intrinsicContentSize == NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric))
        #expect(searchHost.contentCompressionResistancePriority(for: .vertical) == .init(1))
        if #available(macOS 13.0, *) {
            #expect(searchHost.sizingOptions == [])
        }

        let sampleEntry = LocalBrowsingMemoryEntry(
            id: "mem-1",
            url: "https://blog.cloudflare.com/workers-memory-limits",
            origin: "https://blog.cloudflare.com",
            title: "Cloudflare Workers 記憶體限制",
            summary: "預設 128 MB 記憶體上限。",
            keyClaims: ["預設 128 MB 記憶體上限。"],
            tokenWeights: ["cloudflare": 0.7, "worker": 0.7],
            visitedAt: Date()
        )
        let bannerHost = MemorySafeHostingView(
            rootView: RelatedMemoryBannerCard(
                hints: [
                    LocalMemoryRelationHint(
                        targetEntry: sampleEntry,
                        relationType: .contradicts,
                        score: 0.88,
                        rationale: "數據差異：目前頁面提及 512 MB，過往閱讀記載為 128 MB",
                        sharedTerms: ["cloudflare", "worker"]
                    )
                ],
                onOpenURL: { _ in },
                onDismiss: {}
            )
        )
        #expect(bannerHost.intrinsicContentSize == NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric))
        if #available(macOS 13.0, *) {
            #expect(bannerHost.sizingOptions == [])
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 960, height: 640))
        window.contentView = container
        searchHost.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(searchHost)
        NSLayoutConstraint.activate([
            searchHost.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            searchHost.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            searchHost.topAnchor.constraint(equalTo: container.topAnchor),
            searchHost.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        let baselineHeight = window.frame.height
        container.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        #expect(abs(window.frame.height - baselineHeight) <= 0.5)
    }

    // MARK: - 7. CR-S2: URL Userinfo / Sensitive Query / Fragment Stripping & Zero Token/FTS5 Secret Leakage

    @Test("Strips URL userinfo, fragments, and sensitive query params and leaks zero secrets into tokenWeights, FTS5, or SQLite disk")
    func stripsUserinfoFragmentSensitiveQueryAndZeroLeaksSecretsAcrossWeightsAndFTS5() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-memory-crs2-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("browsing_memory.sqlite3")

        let store = LocalBrowsingMemoryStore(storageURL: dbURL)

        let rawURLWithSecrets =
            "https://alice:SuperSecretPass99@docs.example.com/workers/guide?page=2&access_token=tok_leak_999&api_key=ak_leak_888&token=t_leak_777&code=oauth_code_666&session_id=sid_leak_555&password=pw_leak_444&secret=sec_leak_333&auth=auth_leak_222&jwt=jwt_leak_111&misc=sk-or-v1-querysecret999#access_token=frag_leak_000"

        let mixedContent = """
        Cloudflare Workers isolates run with a default 128 MB memory limit and fast cold starts.
        Debug header leaked: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c2VyMTIzIn0.sigtoken9999.
        OpenRouter key sk-or-v1-bodysecret123456 should never enter tokenWeights or FTS5.
        GitHub token ghp_bodygithubsecret789012 must be dropped before indexing.
        Payment card 4532-0151-1283-0366 must never be persisted anywhere on disk.
        Streaming bodies avoids out-of-memory errors when handling large responses.
        """

        let entry = try #require(
            store.indexVisitedPage(
                url: rawURLWithSecrets,
                title: "Cloudflare Workers Memory Guide",
                content: mixedContent,
                isIncognito: false
            )
        )

        // 1. Canonical URL strips userinfo, fragment, and every sensitive query parameter while keeping safe `page=2`.
        #expect(entry.url == "https://docs.example.com/workers/guide?page=2")
        #expect(entry.origin == "https://docs.example.com")

        // 2. Non-secret sentences remain searchable.
        let safeHits = store.semanticSearch(query: "Cloudflare Workers 128 MB streaming", limit: 5)
        #expect(safeHits.count == 1)
        #expect(safeHits.first?.entry.id == entry.id)

        // 3. Zero secret fragments appear in url, summary, keyClaims, tokenWeights, or FTS5 search results.
        let forbiddenFragments = [
            "SuperSecretPass99",
            "alice",
            "tok_leak_999",
            "ak_leak_888",
            "t_leak_777",
            "oauth_code_666",
            "sid_leak_555",
            "pw_leak_444",
            "sec_leak_333",
            "auth_leak_222",
            "jwt_leak_111",
            "querysecret999",
            "frag_leak_000",
            "bodysecret123456",
            "sigtoken9999",
            "bodygithubsecret789012",
            "4532",
            "0366",
        ]

        let joinedWeightKeys = entry.tokenWeights.keys.joined(separator: " ")
        let joinedClaims = entry.keyClaims.joined(separator: " ")
        for fragment in forbiddenFragments {
            let lowerFrag = fragment.lowercased()
            #expect(!entry.url.lowercased().contains(lowerFrag), "Secret leaked in url: \(fragment)")
            #expect(!entry.summary.lowercased().contains(lowerFrag), "Secret leaked in summary: \(fragment)")
            #expect(!joinedClaims.lowercased().contains(lowerFrag), "Secret leaked in keyClaims: \(fragment)")
            #expect(!joinedWeightKeys.lowercased().contains(lowerFrag), "Secret leaked in tokenWeights: \(fragment)")
            #expect(store.semanticSearch(query: fragment, limit: 5).isEmpty, "Secret hit in FTS5/semantic search: \(fragment)")
        }

        // 4. Secret-only page must return nil and write zero entries.
        let secretOnly = store.indexVisitedPage(
            url: "https://paste.example.com/secret-only",
            title: "Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhIn0.secretjwt123",
            content: "sk-or-v1-onlysecret987654 ghp_onlygithubsecret4321 4532 0151 1283 0366",
            isIncognito: false
        )
        #expect(secretOnly == nil)
        #expect(store.totalEntryCount() == 1)

        // 5. Proactive relation lookup also strips secrets before comparing.
        let secretQueryHints = store.findRelatedAndConflictingMemories(
            forURL: "https://alice:pw@other.example.com/page?token=abc",
            title: "sk-or-v1-secret-title-123456",
            content: "Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhIn0.secretjwt123 ghp_othersecret999",
            isIncognito: false
        )
        #expect(secretQueryHints.isEmpty)

        // 6. Inspect raw SQLite + WAL bytes on disk for zero plaintext secret leakage.
        for path in [dbURL.path, "\(dbURL.path)-wal"] where FileManager.default.fileExists(atPath: path) {
            let rawBytes = try Data(contentsOf: URL(fileURLWithPath: path))
            let asciiDump = String(decoding: rawBytes, as: UTF8.self).lowercased()
            for fragment in forbiddenFragments {
                #expect(!asciiDump.contains(fragment.lowercased()), "Raw SQLite file \(path) leaked: \(fragment)")
            }
        }
    }
}
