import Darwin
import Foundation
import PrismAppCore
import Testing

@Suite("TabHibernationStore Concurrency, External 0600 Thumbnails, Legacy Migration & Sanitization Tests")
struct TabHibernationStoreTests {
    private static func makeTempDir(prefix: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    }

    /// Generates deterministic PNG-prefixed binary payload of the exact requested byte size.
    private static func makeSyntheticPngData(size: Int, seed: UInt8) -> Data {
        let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        var bytes = [UInt8](repeating: 0, count: max(size, pngSignature.count))
        for i in 0..<pngSignature.count {
            bytes[i] = pngSignature[i]
        }
        for i in pngSignature.count..<bytes.count {
            bytes[i] = UInt8((Int(seed) &+ (i &* 31) &+ (i >> 3)) & 0xFF)
        }
        return Data(bytes.prefix(size))
    }

    private static func posixPermissions(at url: URL) throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let perms = try #require(attrs[.posixPermissions] as? NSNumber)
        return perms.intValue & 0o777
    }

    // MARK: - 1. 30 Concurrent Save Stress Test (Zero Lost-Update)

    @Test("30 concurrent Task saves across distinct tabs suffer zero Lost-Updates after disk reload")
    func thirtyConcurrentSavesZeroLostUpdates() async throws {
        let tempDir = Self.makeTempDir(prefix: "prism-hib-concurrent")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent(TabHibernationStore.defaultFileName)
        let store = TabHibernationStore(storageURL: storeURL)
        let baseDate = Date(timeIntervalSince1970: 1_770_000_000)

        let expectedRecords: [HibernatedTabRecord] = (0..<30).map { idx in
            let png = (idx % 3 == 0)
                ? Self.makeSyntheticPngData(size: 4096, seed: UInt8(idx + 1))
                : nil
            return HibernatedTabRecord(
                tabId: UUID(),
                url: "https://concurrent-\(idx).example.com/page",
                title: "Concurrent Tab \(idx)",
                scrollX: Double(idx * 2),
                scrollY: Double(idx * 100),
                nonSensitiveFormJson: #"{"draft":"tab-\#(idx)-safe","password":"leak-\#(idx)"}"#,
                thumbnailPngData: png,
                hibernatedAt: baseDate.addingTimeInterval(Double(idx))
            )
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for record in expectedRecords {
                group.addTask {
                    try store.save(record)
                }
            }
            try await group.waitForAll()
        }

        #expect(store.count == 30)
        #expect(try Self.posixPermissions(at: storeURL) == 0o600)

        // Reload via both `reloadFromDisk()` and a fresh store instance to prove disk durability.
        try store.reloadFromDisk()
        #expect(store.count == 30)

        let freshStore = TabHibernationStore(storageURL: storeURL)
        #expect(freshStore.count == 30)
        #expect(freshStore.allRecords().count == 30)

        for expected in expectedRecords {
            let loaded = try #require(freshStore.record(for: expected.tabId))
            #expect(loaded.url == expected.url)
            #expect(loaded.title == expected.title)
            #expect(loaded.scrollX == expected.scrollX)
            #expect(loaded.scrollY == expected.scrollY)
            #expect(loaded.nonSensitiveFormJson == expected.nonSensitiveFormJson)
            #expect(!loaded.nonSensitiveFormJson.contains("password"))
            #expect(loaded.thumbnailPngData == expected.thumbnailPngData)
            if expected.thumbnailPngData != nil {
                let pngURL = freshStore.thumbnailsDirectoryURL
                    .appendingPathComponent("\(expected.tabId.uuidString).png")
                #expect(FileManager.default.fileExists(atPath: pngURL.path))
                #expect(try Self.posixPermissions(at: pngURL) == 0o600)
            }
        }
    }

    // MARK: - 2. Externalized 64 KiB 0600 PNG Thumbnail & Orphan Cleanup

    @Test("64 KiB PNG thumbnail is externalized to 0600 file under 0700 thumbnails/, avoids JSON Base64 bloat, round-trips bit-exact, and cleans up on nil/remove/removeAll")
    func externalized64KiBPngPermissionsRoundTripAndCleanup() throws {
        let tempDir = Self.makeTempDir(prefix: "prism-hib-png")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent(TabHibernationStore.defaultFileName)
        let store = TabHibernationStore(storageURL: storeURL)

        let tabA = UUID()
        let tabB = UUID()
        let png64KiB = Self.makeSyntheticPngData(size: 64 * 1024, seed: 0x5A)
        let pngB = Self.makeSyntheticPngData(size: 16 * 1024, seed: 0xA5)
        let baseDate = Date(timeIntervalSince1970: 1_770_100_000)

        let recordA = HibernatedTabRecord(
            tabId: tabA,
            url: "https://media.example.com/a",
            title: "Media Tab A",
            scrollX: 14,
            scrollY: 920,
            nonSensitiveFormJson: #"{"note":"keep-alpha"}"#,
            thumbnailPngData: png64KiB,
            hibernatedAt: baseDate
        )
        try store.save(recordA)

        // 1. Main JSON must remain compact (no 64 KiB Base64 payload embedded).
        let jsonData = try Data(contentsOf: storeURL)
        #expect(jsonData.count < 4096, "Expected compact metadata JSON without Base64 PNG, got \(jsonData.count) bytes")
        #expect(jsonData.count * 10 < png64KiB.count)
        let jsonText = try #require(String(data: jsonData, encoding: .utf8))
        #expect(!jsonText.contains("thumbnailPngData"))
        #expect(!jsonText.contains("iVBORw0KGgo"))
        #expect(jsonText.contains("\(tabA.uuidString).png"))
        #expect(try Self.posixPermissions(at: storeURL) == 0o600)

        // 2. `thumbnails/` directory is 0700 and `<tabId>.png` is 0600 with exact 64 KiB bytes.
        let thumbDir = store.thumbnailsDirectoryURL
        #expect(FileManager.default.fileExists(atPath: thumbDir.path))
        #expect(try Self.posixPermissions(at: thumbDir) == 0o700)

        let pngURLA = thumbDir.appendingPathComponent("\(tabA.uuidString).png")
        #expect(FileManager.default.fileExists(atPath: pngURLA.path))
        #expect(try Self.posixPermissions(at: pngURLA) == 0o600)
        #expect(try Data(contentsOf: pngURLA) == png64KiB)

        // 3. `reloadFromDisk()` and fresh instance transparently restore bit-exact `thumbnailPngData`.
        try store.reloadFromDisk()
        let reloadedA = try #require(store.record(for: tabA))
        #expect(reloadedA.thumbnailPngData == png64KiB)
        #expect(store.allRecords().first?.thumbnailPngData == png64KiB)

        let freshStore = TabHibernationStore(storageURL: storeURL)
        #expect(try #require(freshStore.record(for: tabA)).thumbnailPngData == png64KiB)

        // 4. Updating the same tab with `thumbnailPngData: nil` deletes the orphaned PNG file immediately.
        let recordANoThumb = HibernatedTabRecord(
            tabId: tabA,
            url: recordA.url,
            title: "Media Tab A Updated",
            scrollX: 14,
            scrollY: 920,
            nonSensitiveFormJson: #"{"note":"keep-alpha"}"#,
            thumbnailPngData: nil,
            hibernatedAt: baseDate.addingTimeInterval(5)
        )
        try store.save(recordANoThumb)
        #expect(!FileManager.default.fileExists(atPath: pngURLA.path))
        try store.reloadFromDisk()
        #expect(try #require(store.record(for: tabA)).thumbnailPngData == nil)

        // 5. Saving two tabs with thumbnails, removing tabA deletes ONLY tabA's PNG.
        try store.saveBatch([
            recordA,
            HibernatedTabRecord(
                tabId: tabB,
                url: "https://media.example.com/b",
                title: "Media Tab B",
                scrollX: 0,
                scrollY: 120,
                nonSensitiveFormJson: "{}",
                thumbnailPngData: pngB,
                hibernatedAt: baseDate.addingTimeInterval(10)
            ),
        ])
        let pngURLB = thumbDir.appendingPathComponent("\(tabB.uuidString).png")
        #expect(FileManager.default.fileExists(atPath: pngURLA.path))
        #expect(FileManager.default.fileExists(atPath: pngURLB.path))

        try store.remove(tabId: tabA)
        #expect(!FileManager.default.fileExists(atPath: pngURLA.path))
        #expect(FileManager.default.fileExists(atPath: pngURLB.path))

        // 6. Sibling window store sharing the same parent directory keeps its PNG when this store calls `removeAll()`.
        let siblingStoreURL = tempDir.appendingPathComponent("hibernation-snapshots-sibling.json")
        let siblingStore = TabHibernationStore(storageURL: siblingStoreURL)
        let siblingTab = UUID()
        let siblingPng = Self.makeSyntheticPngData(size: 8 * 1024, seed: 0x33)
        try siblingStore.save(
            HibernatedTabRecord(
                tabId: siblingTab,
                url: "https://sibling.example.com",
                title: "Sibling",
                scrollX: 0,
                scrollY: 0,
                nonSensitiveFormJson: "{}",
                thumbnailPngData: siblingPng,
                hibernatedAt: baseDate
            )
        )
        let siblingPngURL = siblingStore.thumbnailsDirectoryURL.appendingPathComponent("\(siblingTab.uuidString).png")
        #expect(FileManager.default.fileExists(atPath: siblingPngURL.path))

        try store.removeAll()
        #expect(store.count == 0)
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(!FileManager.default.fileExists(atPath: pngURLB.path))
        #expect(FileManager.default.fileExists(atPath: siblingPngURL.path))
        try siblingStore.reloadFromDisk()
        #expect(try #require(siblingStore.record(for: siblingTab)).thumbnailPngData == siblingPng)
    }

    // MARK: - 3. Legacy Inline Base64 JSON Backward Compatibility & Auto-Migration

    @Test("Legacy v1 inline Base64 JSON loads seamlessly and auto-migrates all thumbnails to 0600 external PNGs on next save")
    func legacyInlineBase64LoadsAndAutoMigrates() throws {
        let tempDir = Self.makeTempDir(prefix: "prism-hib-legacy")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let storeURL = tempDir.appendingPathComponent(TabHibernationStore.defaultFileName)
        let legacyTabA = UUID()
        let legacyTabB = UUID()
        let pngA = Self.makeSyntheticPngData(size: 64 * 1024, seed: 0x11)
        let pngB = Self.makeSyntheticPngData(size: 32 * 1024, seed: 0x22)

        // Write a genuine v1 schema JSON snapshot with inline Base64 `thumbnailPngData` and NO `thumbnails/` directory.
        let legacyPayload: [String: Any] = [
            "schemaVersion": 1,
            "records": [
                [
                    "tabId": legacyTabA.uuidString,
                    "url": "https://legacy-a.example.com",
                    "title": "Legacy A",
                    "scrollX": 5.0,
                    "scrollY": 310.0,
                    "nonSensitiveFormJson": #"{"draft":"legacy-draft-a","password":"legacy-disk-password"}"#,
                    "thumbnailPngData": pngA.base64EncodedString(),
                    "hibernatedAt": "2026-01-01T00:00:00Z",
                ],
                [
                    "tabId": legacyTabB.uuidString,
                    "url": "https://legacy-b.example.com",
                    "title": "Legacy B",
                    "scrollX": 0.0,
                    "scrollY": 640.0,
                    "nonSensitiveFormJson": #"{"draft":"legacy-draft-b"}"#,
                    "thumbnailPngData": pngB.base64EncodedString(),
                    "hibernatedAt": "2026-01-01T00:01:00Z",
                ],
            ],
        ]
        let legacyJsonData = try JSONSerialization.data(withJSONObject: legacyPayload, options: [.sortedKeys])
        try legacyJsonData.write(to: storeURL)
        #expect(legacyJsonData.count > 120_000)

        // 1. Load legacy v1 snapshot without any external PNGs present yet.
        let store = TabHibernationStore(storageURL: storeURL)
        #expect(store.count == 2)
        let loadedA = try #require(store.record(for: legacyTabA))
        let loadedB = try #require(store.record(for: legacyTabB))
        #expect(loadedA.thumbnailPngData == pngA)
        #expect(loadedB.thumbnailPngData == pngB)
        #expect(loadedA.nonSensitiveFormJson == #"{"draft":"legacy-draft-a"}"#)
        #expect(!loadedA.nonSensitiveFormJson.contains("legacy-disk-password"))
        #expect(!FileManager.default.fileExists(atPath: store.thumbnailsDirectoryURL.path))

        // 2. Saving a brand-new tab C automatically migrates legacy tabs A & B to external 0600 PNGs as well.
        let newTabC = UUID()
        let pngC = Self.makeSyntheticPngData(size: 12 * 1024, seed: 0x33)
        try store.save(
            HibernatedTabRecord(
                tabId: newTabC,
                url: "https://new-c.example.com",
                title: "New C",
                scrollX: 1,
                scrollY: 2,
                nonSensitiveFormJson: #"{"draft":"new-c"}"#,
                thumbnailPngData: pngC,
                hibernatedAt: Date(timeIntervalSince1970: 1_770_200_000)
            )
        )

        // Verify JSON shrunk dramatically and no longer contains Base64 `thumbnailPngData`.
        let migratedJsonData = try Data(contentsOf: storeURL)
        let migratedJsonText = try #require(String(data: migratedJsonData, encoding: .utf8))
        #expect(migratedJsonData.count < 4096)
        #expect(!migratedJsonText.contains("thumbnailPngData"))
        #expect(!migratedJsonText.contains("legacy-disk-password"))
        #expect(try Self.posixPermissions(at: storeURL) == 0o600)
        #expect(try Self.posixPermissions(at: store.thumbnailsDirectoryURL) == 0o700)

        // Verify all three external PNG files exist with strict 0600 permissions and exact bytes.
        for (id, expectedPng) in [(legacyTabA, pngA), (legacyTabB, pngB), (newTabC, pngC)] {
            let pngURL = store.thumbnailsDirectoryURL.appendingPathComponent("\(id.uuidString).png")
            #expect(FileManager.default.fileExists(atPath: pngURL.path))
            #expect(try Self.posixPermissions(at: pngURL) == 0o600)
            #expect(try Data(contentsOf: pngURL) == expectedPng)
        }

        // Verify fresh store reload returns all 3 records bit-exact.
        let reloaded = TabHibernationStore(storageURL: storeURL)
        #expect(reloaded.count == 3)
        #expect(try #require(reloaded.record(for: legacyTabA)).thumbnailPngData == pngA)
        #expect(try #require(reloaded.record(for: legacyTabB)).thumbnailPngData == pngB)
        #expect(try #require(reloaded.record(for: newTabC)).thumbnailPngData == pngC)
    }

    // MARK: - 4. Sensitive Form Field Scrubbing Guarantee

    @Test("Passwords, credit card numbers, CVV/CSC, expiry, and API keys are 100% scrubbed across save, saveBatch, and disk reload")
    func sensitiveFormFieldsNeverLeakToDiskOrMemory() throws {
        let tempDir = Self.makeTempDir(prefix: "prism-hib-sanitize")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent(TabHibernationStore.defaultFileName)
        let store = TabHibernationStore(storageURL: storeURL)

        let tab1 = UUID()
        let tab2 = UUID()
        let sensitiveJson = """
        {
            "safe_note": "Project Prism hibernation form state",
            "password": "TopSecretPassword!99",
            "user_passwd": "AnotherSecretPass!88",
            "cc-number": "4532-0151-1283-0366",
            "generic_box": "4532 0151 1283 0366",
            "comment_with_card": "Use 5500-0000-0000-0004 for booking",
            "cc-csc": "741",
            "cvv": "852",
            "cc-exp": "11/29",
            "api_key": "sk-proj-supersecretapikey123456",
            "bearer_note": "Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U"
        }
        """

        let r1 = HibernatedTabRecord(
            tabId: tab1,
            url: "https://checkout.example.com/step1",
            title: "Checkout 1",
            scrollX: 0,
            scrollY: 50,
            nonSensitiveFormJson: sensitiveJson,
            thumbnailPngData: Self.makeSyntheticPngData(size: 1024, seed: 0x01),
            hibernatedAt: Date(timeIntervalSince1970: 1_770_300_000)
        )
        let r2 = HibernatedTabRecord(
            tabId: tab2,
            url: "https://checkout.example.com/step2",
            title: "Checkout 2",
            scrollX: 0,
            scrollY: 150,
            nonSensitiveFormJson: sensitiveJson,
            thumbnailPngData: nil,
            hibernatedAt: Date(timeIntervalSince1970: 1_770_300_010)
        )

        try store.save(r1)
        try store.saveBatch([r2])

        let forbiddenTokens = [
            "TopSecretPassword!99",
            "AnotherSecretPass!88",
            "4532-0151-1283-0366",
            "4532 0151 1283 0366",
            "5500-0000-0000-0004",
            "cc-number",
            "cc-csc",
            "cc-exp",
            "741",
            "852",
            "11/29",
            "sk-proj-supersecretapikey123456",
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9",
        ]

        let diskRaw = try String(contentsOf: storeURL, encoding: .utf8)
        #expect(diskRaw.contains("Project Prism hibernation form state"))
        for secret in forbiddenTokens {
            #expect(!diskRaw.contains(secret), "Disk JSON leaked secret: \(secret)")
        }

        // Also verify `reloadFromDisk()` scrubs any sensitive fields tampered directly into the on-disk JSON.
        let tamperedPayload: [String: Any] = [
            "schemaVersion": 2,
            "records": [
                [
                    "tabId": tab1.uuidString,
                    "url": "https://checkout.example.com/step1",
                    "title": "Checkout 1",
                    "scrollX": 0.0,
                    "scrollY": 50.0,
                    "nonSensitiveFormJson": sensitiveJson,
                    "thumbnailFileName": "\(tab1.uuidString).png",
                    "hibernatedAt": "2026-02-01T00:00:00Z",
                ],
            ],
        ]
        let tamperedData = try JSONSerialization.data(withJSONObject: tamperedPayload, options: [.sortedKeys])
        try tamperedData.write(to: storeURL)

        try store.reloadFromDisk()
        let scrubbedRecord = try #require(store.record(for: tab1))
        #expect(scrubbedRecord.nonSensitiveFormJson == #"{"safe_note":"Project Prism hibernation form state"}"#)
        for secret in forbiddenTokens {
            #expect(!scrubbedRecord.nonSensitiveFormJson.contains(secret), "Reloaded memory record leaked secret: \(secret)")
        }
    }

    // MARK: - 5. Path Traversal, Symlink Rejection & Legacy Removal Migration Safety

    @Test("External thumbnail loader rejects path traversal and symlinks (O_NOFOLLOW), and removing one legacy tab preserves sibling legacy thumbnails")
    func thumbnailPathSafetyAndLegacyRemoveMigration() throws {
        let tempDir = Self.makeTempDir(prefix: "prism-hib-safety")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let storeURL = tempDir.appendingPathComponent(TabHibernationStore.defaultFileName)
        let thumbDir = tempDir.appendingPathComponent("thumbnails", isDirectory: true)
        try FileManager.default.createDirectory(at: thumbDir, withIntermediateDirectories: true)

        // Create a decoy secret file outside `thumbnails/` and a symlink inside `thumbnails/` pointing to it.
        let decoySecretURL = tempDir.appendingPathComponent("secret-outside.png")
        try Data("DO_NOT_READ_SECRET".utf8).write(to: decoySecretURL)

        let traversalTab = UUID()
        let symlinkTab = UUID()
        let symlinkURL = thumbDir.appendingPathComponent("\(symlinkTab.uuidString).png")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: decoySecretURL)

        let hostilePayload: [String: Any] = [
            "schemaVersion": 2,
            "records": [
                [
                    "tabId": traversalTab.uuidString,
                    "url": "https://traversal.example.com",
                    "title": "Traversal",
                    "scrollX": 0.0,
                    "scrollY": 0.0,
                    "nonSensitiveFormJson": "{}",
                    "thumbnailFileName": "../secret-outside.png",
                    "hibernatedAt": "2026-03-01T00:00:00Z",
                ],
                [
                    "tabId": symlinkTab.uuidString,
                    "url": "https://symlink.example.com",
                    "title": "Symlink",
                    "scrollX": 0.0,
                    "scrollY": 0.0,
                    "nonSensitiveFormJson": "{}",
                    "thumbnailFileName": "\(symlinkTab.uuidString).png",
                    "hibernatedAt": "2026-03-01T00:01:00Z",
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: hostilePayload, options: [.sortedKeys]).write(to: storeURL)

        let hostileStore = TabHibernationStore(storageURL: storeURL)
        #expect(try #require(hostileStore.record(for: traversalTab)).thumbnailPngData == nil)
        #expect(try #require(hostileStore.record(for: symlinkTab)).thumbnailPngData == nil)

        // Verify removing one tab from a v1 legacy JSON still migrates the surviving legacy tab's thumbnail.
        let legacyDir = Self.makeTempDir(prefix: "prism-hib-legacy-rm")
        defer { try? FileManager.default.removeItem(at: legacyDir) }
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        let legacyURL = legacyDir.appendingPathComponent(TabHibernationStore.defaultFileName)

        let keepTab = UUID()
        let dropTab = UUID()
        let keepPng = Self.makeSyntheticPngData(size: 8192, seed: 0x77)
        let dropPng = Self.makeSyntheticPngData(size: 4096, seed: 0x88)
        let v1Payload: [String: Any] = [
            "schemaVersion": 1,
            "records": [
                [
                    "tabId": keepTab.uuidString,
                    "url": "https://keep.example.com",
                    "title": "Keep",
                    "scrollX": 0.0,
                    "scrollY": 10.0,
                    "nonSensitiveFormJson": "{}",
                    "thumbnailPngData": keepPng.base64EncodedString(),
                    "hibernatedAt": "2026-03-02T00:00:00Z",
                ],
                [
                    "tabId": dropTab.uuidString,
                    "url": "https://drop.example.com",
                    "title": "Drop",
                    "scrollX": 0.0,
                    "scrollY": 20.0,
                    "nonSensitiveFormJson": "{}",
                    "thumbnailPngData": dropPng.base64EncodedString(),
                    "hibernatedAt": "2026-03-02T00:01:00Z",
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: v1Payload, options: [.sortedKeys]).write(to: legacyURL)

        let legacyStore = TabHibernationStore(storageURL: legacyURL)
        try legacyStore.remove(tabId: dropTab)

        let migratedKeepPngURL = legacyStore.thumbnailsDirectoryURL.appendingPathComponent("\(keepTab.uuidString).png")
        let droppedPngURL = legacyStore.thumbnailsDirectoryURL.appendingPathComponent("\(dropTab.uuidString).png")
        #expect(FileManager.default.fileExists(atPath: migratedKeepPngURL.path))
        #expect(try Self.posixPermissions(at: migratedKeepPngURL) == 0o600)
        #expect(!FileManager.default.fileExists(atPath: droppedPngURL.path))

        let freshLegacyStore = TabHibernationStore(storageURL: legacyURL)
        #expect(freshLegacyStore.count == 1)
        #expect(try #require(freshLegacyStore.record(for: keepTab)).thumbnailPngData == keepPng)
    }
}
