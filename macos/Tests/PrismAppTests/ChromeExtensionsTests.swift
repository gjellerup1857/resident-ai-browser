import AppKit
import CefBridge
import Combine
import CryptoKit
import Foundation
import Testing
@testable import PrismAppCore

// MARK: - Deterministic Test Helpers (CRX2 / CRX3 / Stored ZIP Builders)

private enum ChromeExtensionTestFixtures {
    /// Computes Chromium's 32-character `[a-p]` extension ID from a DER public key (`SHA-256(der)[0..<16]`).
    static func extensionID(fromPublicKeyDER der: Data) -> String {
        let digest = SHA256.hash(data: der)
        var out = ""
        out.reserveCapacity(32)
        for byte in digest.prefix(16) {
            let hi = Int((byte >> 4) & 0x0F)
            let lo = Int(byte & 0x0F)
            out.append(Character(UnicodeScalar(97 + hi)!))
            out.append(Character(UnicodeScalar(97 + lo)!))
        }
        return out
    }

    /// First 16 bytes of `SHA-256(der)` stored in CRX3 `SignedData.crx_id`.
    static func crxIDBytes(fromPublicKeyDER der: Data) -> Data {
        Data(SHA256.hash(data: der).prefix(16))
    }

    /// Encodes an unsigned protobuf varint.
    static func encodeVarint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 {
                byte |= 0x80
            }
            out.append(byte)
        } while v != 0
        return out
    }

    /// Encodes a length-delimited protobuf field (`wireType = 2`).
    static func encodeLengthDelimitedField(fieldNumber: UInt64, payload: Data) -> Data {
        var out = encodeVarint((fieldNumber << 3) | 2)
        out.append(encodeVarint(UInt64(payload.count)))
        out.append(payload)
        return out
    }

    static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    /// Standard IEEE 802.3 CRC-32 used in ZIP local and central headers.
    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                if (crc & 1) != 0 {
                    crc = (crc >> 1) ^ 0xEDB8_8320
                } else {
                    crc >>= 1
                }
            }
        }
        return crc ^ 0xFFFF_FFFF
    }

    /// Builds a valid uncompressed (STORE) ZIP archive from `(relativePath, content)` pairs.
    static func buildStoredZip(entries: [(String, Data)]) -> Data {
        var archive = Data()
        var centralDirectory = Data()

        for (name, content) in entries {
            let nameData = Data(name.utf8)
            let localHeaderOffset = UInt32(archive.count)
            let checksum = crc32(content)
            let size32 = UInt32(content.count)

            // Local file header
            appendUInt32LE(0x0403_4B50, to: &archive)
            appendUInt16LE(20, to: &archive) // version needed
            appendUInt16LE(0, to: &archive) // flags
            appendUInt16LE(0, to: &archive) // compression = store
            appendUInt16LE(0, to: &archive) // mod time
            appendUInt16LE(0, to: &archive) // mod date
            appendUInt32LE(checksum, to: &archive)
            appendUInt32LE(size32, to: &archive)
            appendUInt32LE(size32, to: &archive)
            appendUInt16LE(UInt16(nameData.count), to: &archive)
            appendUInt16LE(0, to: &archive) // extra length
            archive.append(nameData)
            archive.append(content)

            // Central directory file header
            appendUInt32LE(0x0201_4B50, to: &centralDirectory)
            appendUInt16LE(20, to: &centralDirectory) // version made by
            appendUInt16LE(20, to: &centralDirectory) // version needed
            appendUInt16LE(0, to: &centralDirectory) // flags
            appendUInt16LE(0, to: &centralDirectory) // store
            appendUInt16LE(0, to: &centralDirectory) // mod time
            appendUInt16LE(0, to: &centralDirectory) // mod date
            appendUInt32LE(checksum, to: &centralDirectory)
            appendUInt32LE(size32, to: &centralDirectory)
            appendUInt32LE(size32, to: &centralDirectory)
            appendUInt16LE(UInt16(nameData.count), to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory) // extra length
            appendUInt16LE(0, to: &centralDirectory) // comment length
            appendUInt16LE(0, to: &centralDirectory) // disk number
            appendUInt16LE(0, to: &centralDirectory) // internal attrs
            appendUInt32LE(0, to: &centralDirectory) // external attrs (regular file)
            appendUInt32LE(localHeaderOffset, to: &centralDirectory)
            centralDirectory.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDirectory.count)
        archive.append(centralDirectory)

        // End of Central Directory record
        appendUInt32LE(0x0605_4B50, to: &archive)
        appendUInt16LE(0, to: &archive) // disk number
        appendUInt16LE(0, to: &archive) // start disk
        appendUInt16LE(UInt16(entries.count), to: &archive)
        appendUInt16LE(UInt16(entries.count), to: &archive)
        appendUInt32LE(cdSize, to: &archive)
        appendUInt32LE(cdOffset, to: &archive)
        appendUInt16LE(0, to: &archive) // comment length

        return archive
    }

    /// Builds a CRX3 package containing both an unrelated publisher proof and the matching developer proof.
    static func buildCRX3(
        developerPublicKeyDER: Data,
        publisherPublicKeyDER: Data? = nil,
        zipPayload: Data
    ) -> Data {
        var headerProto = Data()

        if let publisherKey = publisherPublicKeyDER {
            var pubProof = encodeLengthDelimitedField(fieldNumber: 1, payload: publisherKey)
            pubProof.append(encodeLengthDelimitedField(fieldNumber: 2, payload: Data([0xAA, 0xBB, 0xCC])))
            headerProto.append(encodeLengthDelimitedField(fieldNumber: 2, payload: pubProof))
        }

        var devProof = encodeLengthDelimitedField(fieldNumber: 1, payload: developerPublicKeyDER)
        devProof.append(encodeLengthDelimitedField(fieldNumber: 2, payload: Data([0x11, 0x22, 0x33])))
        headerProto.append(encodeLengthDelimitedField(fieldNumber: 2, payload: devProof))

        let signedData = encodeLengthDelimitedField(
            fieldNumber: 1,
            payload: crxIDBytes(fromPublicKeyDER: developerPublicKeyDER)
        )
        headerProto.append(encodeLengthDelimitedField(fieldNumber: 10000, payload: signedData))

        var crx = Data("Cr24".utf8)
        appendUInt32LE(3, to: &crx)
        appendUInt32LE(UInt32(headerProto.count), to: &crx)
        crx.append(headerProto)
        crx.append(zipPayload)
        return crx
    }

    /// Builds a CRX2 package with the supplied DER public key and ZIP payload.
    static func buildCRX2(publicKeyDER: Data, zipPayload: Data) -> Data {
        let signature = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03, 0x04])
        var crx = Data("Cr24".utf8)
        appendUInt32LE(2, to: &crx)
        appendUInt32LE(UInt32(publicKeyDER.count), to: &crx)
        appendUInt32LE(UInt32(signature.count), to: &crx)
        crx.append(publicKeyDER)
        crx.append(signature)
        crx.append(zipPayload)
        return crx
    }

    static func makeTempDirectory(label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-ext-tests-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

// MARK: - Isolated Streaming URLProtocol Mock

private final class MockStreamingCRXURLProtocol: URLProtocol, @unchecked Sendable {
    struct MockPlan: Sendable {
        let statusCode: Int
        let headers: [String: String]
        let chunks: [Data]
        let interChunkDelayMs: UInt32
    }

    private final class PlanStore: @unchecked Sendable {
        private let lock = NSLock()
        private var plansByExtensionID: [String: MockPlan] = [:]
        private var recordedRangeHeadersByExtensionID: [String: [String]] = [:]

        func register(extensionID: String, plan: MockPlan) {
            lock.lock()
            plansByExtensionID[extensionID] = plan
            recordedRangeHeadersByExtensionID.removeValue(forKey: extensionID)
            lock.unlock()
        }

        func unregister(extensionID: String) {
            lock.lock()
            plansByExtensionID.removeValue(forKey: extensionID)
            recordedRangeHeadersByExtensionID.removeValue(forKey: extensionID)
            lock.unlock()
        }

        func plan(for request: URLRequest) -> MockPlan? {
            guard let query = request.url?.absoluteString else { return nil }
            let rangeHeader = request.value(forHTTPHeaderField: "Range")
            lock.lock()
            defer { lock.unlock() }
            for (extID, plan) in plansByExtensionID {
                if query.contains(extID) {
                    if let rangeHeader {
                        recordedRangeHeadersByExtensionID[extID, default: []].append(rangeHeader)
                    }
                    return plan
                }
            }
            return nil
        }

        func rangeHeaders(for extensionID: String) -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return recordedRangeHeadersByExtensionID[extensionID] ?? []
        }
    }

    private static let store = PlanStore()

    static func register(extensionID: String, plan: MockPlan) {
        store.register(extensionID: extensionID, plan: plan)
    }

    static func unregister(extensionID: String) {
        store.unregister(extensionID: extensionID)
    }

    static func recordedRangeHeaders(for extensionID: String) -> [String] {
        store.rangeHeaders(for: extensionID)
    }

    private static func plan(for request: URLRequest) -> MockPlan? {
        store.plan(for: request)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let plan = Self.plan(for: request) else {
            client?.urlProtocol(
                self,
                didFailWithError: URLError(.resourceUnavailable)
            )
            return
        }

        let response = HTTPURLResponse(
            url: url,
            statusCode: plan.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: plan.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            for chunk in plan.chunks {
                if self.isStopped { return }
                self.client?.urlProtocol(self, didLoad: chunk)
                if plan.interChunkDelayMs > 0 {
                    usleep(plan.interChunkDelayMs * 1000)
                }
            }
            if !self.isStopped {
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    private let stopLock = NSLock()
    private var _stopped = false
    private var isStopped: Bool {
        stopLock.lock()
        defer { stopLock.unlock() }
        return _stopped
    }

    override func stopLoading() {
        stopLock.lock()
        _stopped = true
        stopLock.unlock()
    }
}

// MARK: - EXT-01 Tests

@Suite("EXT-01 Chrome Extensions, CRX Public Key Injection & chrome-extension:// Resolution")
struct ChromeExtensionsTests {
    // MARK: 1. CRX3 & CRX2 Public Key Extraction + Automatic manifest.json `"key"` Injection

    @Test("CRX3 selects developer public_key matching crx_id over unrelated publisher key and injects manifest.json key")
    @MainActor
    func crx3PublicKeyExtractionAndManifestInjection() async throws {
        let publisherKey = Data("MOCK-CWS-PUBLISHER-KEY-DER-BYTES-0001".utf8)
        let developerKey = Data("MOCK-BITWARDEN-DEVELOPER-KEY-DER-BYTES-9999".utf8)
        let expectedID = ChromeExtensionTestFixtures.extensionID(fromPublicKeyDER: developerKey)
        let expectedKeyBase64 = developerKey.base64EncodedString()

        let manifestJSON = """
        {
          "manifest_version": 3,
          "name": "Bitwarden Test",
          "version": "2026.1.0",
          "description": "Vault extension for CRX3 key injection verification",
          "action": { "default_popup": "popup/index.html" },
          "background": { "service_worker": "background.js" }
        }
        """
        let zipPayload = ChromeExtensionTestFixtures.buildStoredZip(entries: [
            ("manifest.json", Data(manifestJSON.utf8)),
            ("popup/index.html", Data("<!doctype html><html><body>Popup</body></html>".utf8)),
            ("background.js", Data("console.log('bg');".utf8)),
        ])
        let crx3Data = ChromeExtensionTestFixtures.buildCRX3(
            developerPublicKeyDER: developerKey,
            publisherPublicKeyDER: publisherKey,
            zipPayload: zipPayload
        )

        // Direct C-bridge probe + extraction must select the developer key (NOT the publisher key).
        let extractedBase64 = ChromeExtensionManager.extractCRXPublicKeyBase64(from: crx3Data)
        #expect(extractedBase64 == expectedKeyBase64)

        // Malformed CRX3 where `SignedData.crx_id` matches NO proof key must return nil
        // (never falling back to an unrelated publisher key).
        var mismatchedHeader = ChromeExtensionTestFixtures.encodeLengthDelimitedField(
            fieldNumber: 2,
            payload: ChromeExtensionTestFixtures.encodeLengthDelimitedField(
                fieldNumber: 1,
                payload: publisherKey
            )
        )
        mismatchedHeader.append(
            ChromeExtensionTestFixtures.encodeLengthDelimitedField(
                fieldNumber: 10000,
                payload: ChromeExtensionTestFixtures.encodeLengthDelimitedField(
                    fieldNumber: 1,
                    payload: ChromeExtensionTestFixtures.crxIDBytes(fromPublicKeyDER: developerKey)
                )
            )
        )
        var mismatchedCRX3 = Data("Cr24".utf8)
        ChromeExtensionTestFixtures.appendUInt32LE(3, to: &mismatchedCRX3)
        ChromeExtensionTestFixtures.appendUInt32LE(UInt32(mismatchedHeader.count), to: &mismatchedCRX3)
        mismatchedCRX3.append(mismatchedHeader)
        mismatchedCRX3.append(zipPayload)
        #expect(ChromeExtensionManager.extractCRXPublicKeyBase64(from: mismatchedCRX3) == nil)

        // End-to-end install writes `"key"` into managed `manifest.json` and detects background service.
        let tempStorage = try ChromeExtensionTestFixtures.makeTempDirectory(label: "crx3-inject")
        defer { try? FileManager.default.removeItem(at: tempStorage) }

        let manager = ChromeExtensionManager(storageDirectoryURL: tempStorage)
        let record = try await manager.installFromCRXData(crx3Data, expectedExtensionID: expectedID)

        #expect(record.id == expectedID)
        #expect(record.hasBackgroundService == true)
        #expect(record.isPinnedToToolbar == true)
        #expect(ChromeExtensionManager.manifestHasKeyField(at: record.installPath) == true)

        let persistedManifestURL = URL(fileURLWithPath: record.installPath, isDirectory: true)
            .appendingPathComponent("manifest.json")
        let persistedJSON = try JSONSerialization.jsonObject(
            with: Data(contentsOf: persistedManifestURL),
            options: []
        ) as? [String: Any]
        #expect(persistedJSON?["key"] as? String == expectedKeyBase64)
        #expect(persistedJSON?["name"] as? String == "Bitwarden Test")
    }

    @Test("CRX2 extracts public_key Base64 and preserves an existing manifest.json key without overwriting")
    @MainActor
    func crx2PublicKeyExtractionAndPreserveExistingKey() async throws {
        let crx2Key = Data("MOCK-CRX2-RSA-PUBLIC-KEY-DER-BYTES-4242".utf8)
        let expectedID = ChromeExtensionTestFixtures.extensionID(fromPublicKeyDER: crx2Key)
        let existingManifestKey = "EXISTING_CUSTOM_MANIFEST_KEY_BASE64=="

        let manifestJSON = """
        {
          "manifest_version": 2,
          "name": "Legacy CRX2 Tool",
          "version": "1.2.3",
          "key": "\(existingManifestKey)",
          "content_scripts": [
            {
              "matches": ["https://example.com/*"],
              "js": ["content.js"]
            }
          ]
        }
        """
        let zipPayload = ChromeExtensionTestFixtures.buildStoredZip(entries: [
            ("manifest.json", Data(manifestJSON.utf8)),
            ("content.js", Data("window.__legacyCrx2 = true;".utf8)),
        ])
        let crx2Data = ChromeExtensionTestFixtures.buildCRX2(
            publicKeyDER: crx2Key,
            zipPayload: zipPayload
        )

        #expect(ChromeExtensionManager.extractCRXPublicKeyBase64(from: crx2Data) == crx2Key.base64EncodedString())

        let tempStorage = try ChromeExtensionTestFixtures.makeTempDirectory(label: "crx2-preserve")
        defer { try? FileManager.default.removeItem(at: tempStorage) }

        let manager = ChromeExtensionManager(storageDirectoryURL: tempStorage)
        let record = try await manager.installFromCRXData(crx2Data, expectedExtensionID: expectedID)

        #expect(record.id == expectedID)
        #expect(record.hasBackgroundService == false)
        // Pure content-script extension with `"key"` already present does not require restart.
        #expect(manager.requiresRestartToActivate(record) == false)

        let persistedManifestURL = URL(fileURLWithPath: record.installPath, isDirectory: true)
            .appendingPathComponent("manifest.json")
        let persistedJSON = try JSONSerialization.jsonObject(
            with: Data(contentsOf: persistedManifestURL),
            options: []
        ) as? [String: Any]
        #expect(persistedJSON?["key"] as? String == existingManifestKey)
    }

    // MARK: 2. AddressBarInputResolver `chrome-extension://` Validation & Anti-Traversal

    @Test("AddressBarInputResolver preserves valid chrome-extension:// URLs and blocks traversal/invalid IDs")
    func addressBarChromeExtensionResolution() {
        let validID = "nngceckbapebfimnlniiiahkandclblb"
        let validPopup = "chrome-extension://\(validID)/popup/index.html"
        let validUpperWithQuery = "CHROME-EXTENSION://\(validID.uppercased())/options.html?tab=vault#sec"

        #expect(AddressBarInputResolver.isChromeExtensionURL(validPopup) == true)
        #expect(AddressBarInputResolver.resolve(validPopup) == validPopup)
        #expect(AddressBarInputResolver.displayTitle(for: validPopup) == "擴充功能彈窗")

        #expect(AddressBarInputResolver.isChromeExtensionURL(validUpperWithQuery) == true)
        #expect(
            AddressBarInputResolver.resolve(validUpperWithQuery)
                == "chrome-extension://\(validID)/options.html?tab=vault#sec"
        )
        #expect(AddressBarInputResolver.displayTitle(for: validUpperWithQuery) == "擴充功能設定")
        #expect(
            AddressBarInputResolver.displayTitle(for: "chrome-extension://\(validID)/page.html")
                == "擴充功能"
        )

        // Malformed IDs, missing relative paths, path traversal, backslashes, and NUL must be rejected.
        let unsafeCandidates = [
            "chrome-extension://invalid-id/popup.html",
            "chrome-extension://zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz/popup.html",
            "chrome-extension://\(validID)",
            "chrome-extension://\(validID)/",
            "chrome-extension://\(validID)/../etc/passwd",
            "chrome-extension://\(validID)/popup/../../secret.html",
            "chrome-extension://\(validID)/popup/%2e%2e/secret.html",
            "chrome-extension://\(validID)/popup/%2E./secret.html",
            "chrome-extension://\(validID)/popup/%252e%252e/secret.html",
            "chrome-extension://\(validID)/popup\\index.html",
            "chrome-extension://\(validID)/popup/%5cindex.html",
            "chrome-extension://\(validID)/popup/index.html\0.txt",
            "chrome-extension://\(validID)/popup/%00index.html",
        ]

        for candidate in unsafeCandidates {
            #expect(AddressBarInputResolver.isChromeExtensionURL(candidate) == false)
            let resolved = AddressBarInputResolver.resolve(candidate)
            #expect(resolved.hasPrefix("https://www.google.com/search?q="))
        }
    }

    // MARK: 3. Pinning Persistence & Legacy registry.json Backward Compatibility

    @Test("isPinnedToToolbar persists across reloads and legacy registry.json defaults to pinned=true, background=false")
    @MainActor
    func pinningPersistenceAndLegacyRegistryCompatibility() throws {
        let tempStorage = try ChromeExtensionTestFixtures.makeTempDirectory(label: "pin-compat")
        defer { try? FileManager.default.removeItem(at: tempStorage) }

        let extID = "abcdefghijklmnopabcdefghijklmnop"
        let extDir = tempStorage.appendingPathComponent(extID, isDirectory: true)
            .appendingPathComponent("1.0.0", isDirectory: true)
        try FileManager.default.createDirectory(at: extDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Legacy Ext","version":"1.0.0"}"#.utf8)
            .write(to: extDir.appendingPathComponent("manifest.json"))

        // Write a legacy registry.json omitting `isPinnedToToolbar` and `hasBackgroundService`.
        let legacyRegistryJSON = """
        [
          {
            "id": "\(extID)",
            "name": "Legacy Ext",
            "version": "1.0.0",
            "description": "Old format",
            "installPath": "\(extDir.path)",
            "manifestVersion": 3,
            "isEnabled": true,
            "contentScripts": [],
            "permissions": [],
            "installedAt": "2026-01-01T00:00:00Z",
            "isUnpacked": false
          }
        ]
        """
        try Data(legacyRegistryJSON.utf8)
            .write(to: tempStorage.appendingPathComponent("registry.json"))

        let manager1 = ChromeExtensionManager(storageDirectoryURL: tempStorage)
        let loaded = try #require(manager1.extensionRecord(forID: extID))
        #expect(loaded.isPinnedToToolbar == true)
        #expect(loaded.hasBackgroundService == false)
        #expect(manager1.pinnedExtensions.count == 1)
        // Legacy managed extension missing `"key"` in manifest.json honestly reports restart needed.
        #expect(manager1.requiresRestartToActivate(loaded) == true)
        #expect(manager1.extensionNeedsRestart(loaded) == true)

        // Unpin and verify persistence across manager reload.
        manager1.setPinnedToToolbar(false, forID: extID)
        #expect(manager1.pinnedExtensions.isEmpty)

        let manager2 = ChromeExtensionManager(storageDirectoryURL: tempStorage)
        let reloaded = try #require(manager2.extensionRecord(forID: extID))
        #expect(reloaded.isPinnedToToolbar == false)
        #expect(manager2.pinnedExtensions.isEmpty)

        // Re-pinning restores toolbar inclusion.
        manager2.setPinnedToToolbar(true, forID: extID)
        #expect(manager2.pinnedExtensions.count == 1)
    }

    // MARK: 4. Streaming Download Progress & Error Handling

    @Test("ChromeExtensionInstallState.downloading computes clamped progressFraction accurately")
    func installStateProgressFraction() {
        let unknown = ChromeExtensionInstallState.downloading(
            extensionID: "abcdefghijklmnopabcdefghijklmnop",
            receivedBytes: 256_000,
            expectedBytes: -1
        )
        #expect(unknown.isBusy == true)
        #expect(unknown.activeExtensionID == "abcdefghijklmnopabcdefghijklmnop")
        #expect(unknown.progressFraction == nil)

        let half = ChromeExtensionInstallState.downloading(
            extensionID: "abcdefghijklmnopabcdefghijklmnop",
            receivedBytes: 512_000,
            expectedBytes: 1_024_000
        )
        #expect(half.progressFraction == 0.5)

        let over = ChromeExtensionInstallState.downloading(
            extensionID: "abcdefghijklmnopabcdefghijklmnop",
            receivedBytes: 2_000_000,
            expectedBytes: 1_000_000
        )
        #expect(over.progressFraction == 1.0)
    }

    @Test("installFromWebStore streams multi-chunk CRX3 with monotonic byte progress and handles 204/500/>100MB errors")
    @MainActor
    func streamingWebStoreDownloadProgressAndErrors() async throws {
        let devKey = Data("MOCK-STREAMING-EXT-KEY-DER-BYTES-7777".utf8)
        let extID = ChromeExtensionTestFixtures.extensionID(fromPublicKeyDER: devKey)

        // Build a ~400 KiB CRX3 payload so ~128 KiB strides emit multiple progress updates.
        let largeAsset = Data(repeating: 0x41, count: 400 * 1024)
        let manifestJSON = """
        {
          "manifest_version": 3,
          "name": "Streaming Test Ext",
          "version": "3.0.0",
          "background": { "service_worker": "bg.js" }
        }
        """
        let zipPayload = ChromeExtensionTestFixtures.buildStoredZip(entries: [
            ("manifest.json", Data(manifestJSON.utf8)),
            ("bg.js", Data("console.log('stream');".utf8)),
            ("assets/data.bin", largeAsset),
        ])
        let crxData = ChromeExtensionTestFixtures.buildCRX3(
            developerPublicKeyDER: devKey,
            zipPayload: zipPayload
        )

        let chunkSize = 140 * 1024
        var chunks: [Data] = []
        var offset = 0
        while offset < crxData.count {
            let end = min(offset + chunkSize, crxData.count)
            chunks.append(crxData.subdata(in: offset..<end))
            offset = end
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockStreamingCRXURLProtocol.self]
        let mockSession = URLSession(configuration: sessionConfig)

        let tempStorage = try ChromeExtensionTestFixtures.makeTempDirectory(label: "stream-dl")
        defer {
            MockStreamingCRXURLProtocol.unregister(extensionID: extID)
            try? FileManager.default.removeItem(at: tempStorage)
        }

        MockStreamingCRXURLProtocol.register(
            extensionID: extID,
            plan: .init(
                statusCode: 200,
                headers: ["Content-Length": "\(crxData.count)"],
                chunks: chunks,
                interChunkDelayMs: 15
            )
        )

        let manager = ChromeExtensionManager(
            storageDirectoryURL: tempStorage,
            urlSession: mockSession
        )

        var observedProgressStates: [(Int64, Int64)] = []
        let cancellable = manager.$installState.sink { state in
            if case .downloading(_, let received, let expected) = state {
                observedProgressStates.append((received, expected))
            }
        }
        defer { cancellable.cancel() }

        let installed = try await manager.installFromWebStore(input: extID)
        #expect(installed.id == extID)
        #expect(installed.hasBackgroundService == true)
        #expect(manager.installState == .idle)
        #expect(ChromeExtensionManager.manifestHasKeyField(at: installed.installPath) == true)

        // Verify expectedBytes and non-zero receivedBytes progress transitions were observed.
        let observedPositiveBytes = observedProgressStates.contains { $0.0 > 0 && $0.1 == Int64(crxData.count) }
        #expect(observedPositiveBytes == true)

        // HTTP 204 -> unavailableOnWebStore
        let id204 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        MockStreamingCRXURLProtocol.register(
            extensionID: id204,
            plan: .init(statusCode: 204, headers: [:], chunks: [], interChunkDelayMs: 0)
        )
        defer { MockStreamingCRXURLProtocol.unregister(extensionID: id204) }
        await #expect(throws: ChromeExtensionError.unavailableOnWebStore(id204)) {
            try await manager.installFromWebStore(input: id204)
        }

        // HTTP 500 -> downloadFailed(statusCode: 500)
        let id500 = "cccccccccccccccccccccccccccccccc"
        MockStreamingCRXURLProtocol.register(
            extensionID: id500,
            plan: .init(statusCode: 500, headers: [:], chunks: [], interChunkDelayMs: 0)
        )
        defer { MockStreamingCRXURLProtocol.unregister(extensionID: id500) }
        do {
            _ = try await manager.installFromWebStore(input: id500)
            Issue.record("Expected HTTP 500 to throw ChromeExtensionError.downloadFailed")
        } catch let error as ChromeExtensionError {
            if case .downloadFailed(let statusCode, _) = error {
                #expect(statusCode == 500)
            } else {
                Issue.record("Unexpected ChromeExtensionError: \(error)")
            }
        }

        // Content-Length > 100 MB -> immediate packageTooLarge cancellation
        let idTooBig = "dddddddddddddddddddddddddddddddd"
        let oversize = 101 * 1024 * 1024
        MockStreamingCRXURLProtocol.register(
            extensionID: idTooBig,
            plan: .init(
                statusCode: 200,
                headers: ["Content-Length": "\(oversize)"],
                chunks: [Data(repeating: 0, count: 64)],
                interChunkDelayMs: 0
            )
        )
        defer { MockStreamingCRXURLProtocol.unregister(extensionID: idTooBig) }
        await #expect(throws: ChromeExtensionError.packageTooLarge(oversize)) {
            try await manager.installFromWebStore(input: idTooBig)
        }
    }

    // MARK: 5. Runtime Load Check & Direct Isolated Page Event Channel (`cws_install_request`)

    @Test("Runtime loaded check returns false for unloaded dirs and prism_cef_host_post_page_event isolates events from console logs")
    @MainActor
    func runtimeLoadedCheckAndIsolatedCwsInstallPageEvent() {
        #expect(ChromeExtensionManager.isExtensionLoadedInRuntime(installPath: "/nonexistent/ext/dir") == false)
        #expect(prism_cef_is_extension_loaded_in_runtime(nil) == false)

        let config = PrismCefHostConfig(
            target_kind: .mainTab,
            target_id: nil,
            initial_url: nil,
            width: 800,
            height: 600
        )
        let host = prism_cef_host_create(config)
        #expect(host != nil)
        guard let host else { return }
        defer { prism_cef_host_destroy(host) }

        final class EventCollector: @unchecked Sendable {
            var events: [(PrismCefPageEventKind, String)] = []
        }
        let collector = EventCollector()
        let rawCtx = Unmanaged.passUnretained(collector).toOpaque()

        prism_cef_host_register_page_event_callback(
            host,
            { _, kind, payloadPtr, ctx in
                guard let ctx else { return }
                let target = Unmanaged<EventCollector>.fromOpaque(ctx).takeUnretainedValue()
                target.events.append((kind, String(cString: payloadPtr)))
            },
            rawCtx
        )
        defer { prism_cef_host_register_page_event_callback(host, nil, nil) }

        let payload = #"{"kind":"cws_install_request","extension_id":"nngceckbapebfimnlniiiahkandclblb","page_url":"https://chromewebstore.google.com/detail/bitwarden/nngceckbapebfimnlniiiahkandclblb","page_title":"Bitwarden"}"#
        let posted = payload.withCString { ptr in
            prism_cef_host_post_page_event(host, ptr)
        }
        #expect(posted == true)
        #expect(collector.events.count == 1)
        #expect(collector.events[0].0 == .custom)
        #expect(collector.events[0].1.contains("cws_install_request"))
        #expect(collector.events[0].1.contains("nngceckbapebfimnlniiiahkandclblb"))

        // Event must NEVER leak into the page console log ring buffer.
        let consoleLen = prism_cef_host_copy_console_logs_json(host, .verbose, 0, nil, 0)
        var consoleBuf = [CChar](repeating: 0, count: consoleLen + 1)
        _ = prism_cef_host_copy_console_logs_json(host, .verbose, 0, &consoleBuf, consoleBuf.count)
        let consoleJSON = consoleBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        #expect(consoleJSON == "[]")
    }

    // MARK: 6. Legacy Missing-Key Repair via 64 KiB Range Request & Honest Restart Gate

    @Test("Legacy extension missing manifest.json key requires restart and auto-repairs via HTTP 206 64 KiB CRX3 Range header")
    @MainActor
    func legacyMissingManifestKeyRepairViaRange206AndRestartGate() async throws {
        let publisherKey = Data("MOCK-REPAIR-PUBLISHER-KEY-DER-BYTES-0001".utf8)
        let developerKey = Data("MOCK-REPAIR-BITWARDEN-DEV-KEY-DER-BYTES-2026".utf8)
        let extID = ChromeExtensionTestFixtures.extensionID(fromPublicKeyDER: developerKey)
        let expectedKeyBase64 = developerKey.base64EncodedString()

        let tempStorage = try ChromeExtensionTestFixtures.makeTempDirectory(label: "repair-missing-key")
        defer {
            MockStreamingCRXURLProtocol.unregister(extensionID: extID)
            try? FileManager.default.removeItem(at: tempStorage)
        }

        let extDir = tempStorage
            .appendingPathComponent(extID, isDirectory: true)
            .appendingPathComponent("2026.11.2", isDirectory: true)
        try FileManager.default.createDirectory(at: extDir, withIntermediateDirectories: true)

        // Legacy manifest.json without `"key"` (matching extensions installed before EXT-01).
        let legacyManifest = """
        {
          "manifest_version": 3,
          "name": "Bitwarden Legacy",
          "version": "2026.11.2",
          "action": { "default_popup": "popup/index.html" },
          "background": { "service_worker": "background.js" }
        }
        """
        try Data(legacyManifest.utf8).write(to: extDir.appendingPathComponent("manifest.json"))

        let registryJSON = """
        [
          {
            "id": "\(extID)",
            "name": "Bitwarden Legacy",
            "version": "2026.11.2",
            "description": "Legacy install missing key",
            "installPath": "\(extDir.path)",
            "manifestVersion": 3,
            "isEnabled": true,
            "contentScripts": [],
            "popupPath": "popup/index.html",
            "permissions": [],
            "installedAt": "2026-01-01T00:00:00Z",
            "isUnpacked": false,
            "isPinnedToToolbar": true,
            "hasBackgroundService": true
          }
        ]
        """
        try Data(registryJSON.utf8).write(to: tempStorage.appendingPathComponent("registry.json"))

        // Build a Range 206 partial payload containing ONLY the CRX3 header + truncated 256-byte ZIP prefix
        // (simulating `Range: bytes=0-65535` on a 35 MB archive without downloading the full ZIP).
        let truncatedZipPrefix = Data("PK\u{03}\u{04}".utf8) + Data(repeating: 0x55, count: 256)
        let crx3HeaderPrefix = ChromeExtensionTestFixtures.buildCRX3(
            developerPublicKeyDER: developerKey,
            publisherPublicKeyDER: publisherKey,
            zipPayload: truncatedZipPrefix
        )

        MockStreamingCRXURLProtocol.register(
            extensionID: extID,
            plan: .init(
                statusCode: 206,
                headers: [
                    "Content-Range": "bytes 0-\(crx3HeaderPrefix.count - 1)/36595712",
                    "Content-Length": "\(crx3HeaderPrefix.count)",
                ],
                chunks: [crx3HeaderPrefix],
                interChunkDelayMs: 0
            )
        )

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockStreamingCRXURLProtocol.self]
        let mockSession = URLSession(configuration: sessionConfig)

        let manager = ChromeExtensionManager(
            storageDirectoryURL: tempStorage,
            urlSession: mockSession
        )
        let loaded = try #require(manager.extensionRecord(forID: extID))
        #expect(ChromeExtensionManager.manifestHasKeyField(at: loaded.installPath) == false)
        #expect(manager.requiresRestartToActivate(loaded) == true)

        final class BroadcastCounter: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            func increment() {
                lock.lock()
                count += 1
                lock.unlock()
            }
        }
        let counter = BroadcastCounter()
        let observer = NotificationCenter.default.addObserver(
            forName: .prismExtensionsDidChange,
            object: manager,
            queue: nil
        ) { _ in
            counter.increment()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let repairedCount = await manager.repairMissingManifestKeysIfNeeded()
        #expect(repairedCount == 1)
        #expect(counter.count >= 1)
        #expect(MockStreamingCRXURLProtocol.recordedRangeHeaders(for: extID) == ["bytes=0-65535"])
        #expect(ChromeExtensionManager.manifestHasKeyField(at: loaded.installPath) == true)

        let updatedManifest = try JSONSerialization.jsonObject(
            with: Data(contentsOf: extDir.appendingPathComponent("manifest.json")),
            options: []
        ) as? [String: Any]
        #expect(updatedManifest?["key"] as? String == expectedKeyBase64)
        #expect(updatedManifest?["name"] as? String == "Bitwarden Legacy")

        // Still requires one restart in the current process because CEF launched before `"key"` existed.
        #expect(manager.requiresRestartToActivate(loaded) == true)

        // Second call is an idempotent no-op (no extra network request).
        let secondPass = await manager.repairMissingManifestKeysIfNeeded()
        #expect(secondPass == 0)
        #expect(MockStreamingCRXURLProtocol.recordedRangeHeaders(for: extID).count == 1)
    }

    @Test("repairMissingManifestKeysIfNeeded caps HTTP 200 full streams at 64 KiB and rejects mismatched public keys")
    @MainActor
    func repairKeyCapsHttp200AndRejectsMismatchedPublicKey() async throws {
        let validDevKey = Data("MOCK-HTTP200-DEV-KEY-DER-BYTES-3333".utf8)
        let validID = ChromeExtensionTestFixtures.extensionID(fromPublicKeyDER: validDevKey)

        let wrongDevKey = Data("MOCK-WRONG-EXT-KEY-DER-BYTES-4444".utf8)
        let spoofedID = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"

        let tempStorage = try ChromeExtensionTestFixtures.makeTempDirectory(label: "repair-200-and-mismatch")
        defer {
            MockStreamingCRXURLProtocol.unregister(extensionID: validID)
            MockStreamingCRXURLProtocol.unregister(extensionID: spoofedID)
            try? FileManager.default.removeItem(at: tempStorage)
        }

        let validDir = tempStorage.appendingPathComponent(validID, isDirectory: true).appendingPathComponent("1.0.0", isDirectory: true)
        let spoofDir = tempStorage.appendingPathComponent(spoofedID, isDirectory: true).appendingPathComponent("1.0.0", isDirectory: true)
        try FileManager.default.createDirectory(at: validDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: spoofDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"HTTP200 Ext","version":"1.0.0"}"#.utf8)
            .write(to: validDir.appendingPathComponent("manifest.json"))
        try Data(#"{"manifest_version":3,"name":"Spoof Ext","version":"1.0.0"}"#.utf8)
            .write(to: spoofDir.appendingPathComponent("manifest.json"))

        let registryJSON = """
        [
          {
            "id": "\(validID)",
            "name": "HTTP200 Ext",
            "version": "1.0.0",
            "description": "",
            "installPath": "\(validDir.path)",
            "manifestVersion": 3,
            "isEnabled": true,
            "contentScripts": [],
            "permissions": [],
            "installedAt": "2026-01-01T00:00:00Z",
            "isUnpacked": false
          },
          {
            "id": "\(spoofedID)",
            "name": "Spoof Ext",
            "version": "1.0.0",
            "description": "",
            "installPath": "\(spoofDir.path)",
            "manifestVersion": 3,
            "isEnabled": true,
            "contentScripts": [],
            "permissions": [],
            "installedAt": "2026-01-01T00:00:00Z",
            "isUnpacked": false
          }
        ]
        """
        try Data(registryJSON.utf8).write(to: tempStorage.appendingPathComponent("registry.json"))

        // Server ignores Range and sends HTTP 200 with 200 KiB body -> prefix cap truncates at 64 KiB and succeeds.
        let oversizedPayload = ChromeExtensionTestFixtures.buildCRX3(
            developerPublicKeyDER: validDevKey,
            zipPayload: Data(repeating: 0x22, count: 200 * 1024)
        )
        MockStreamingCRXURLProtocol.register(
            extensionID: validID,
            plan: .init(
                statusCode: 200,
                headers: ["Content-Length": "\(oversizedPayload.count)"],
                chunks: [
                    oversizedPayload.subdata(in: 0..<(40 * 1024)),
                    oversizedPayload.subdata(in: (40 * 1024)..<(120 * 1024)),
                    oversizedPayload.subdata(in: (120 * 1024)..<oversizedPayload.count),
                ],
                interChunkDelayMs: 5
            )
        )

        // Server returns a valid CRX3 for a DIFFERENT extension ID -> SHA-256 check must reject it.
        let mismatchedPayload = ChromeExtensionTestFixtures.buildCRX3(
            developerPublicKeyDER: wrongDevKey,
            zipPayload: Data(repeating: 0x33, count: 128)
        )
        MockStreamingCRXURLProtocol.register(
            extensionID: spoofedID,
            plan: .init(
                statusCode: 206,
                headers: ["Content-Length": "\(mismatchedPayload.count)"],
                chunks: [mismatchedPayload],
                interChunkDelayMs: 0
            )
        )

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockStreamingCRXURLProtocol.self]
        let manager = ChromeExtensionManager(
            storageDirectoryURL: tempStorage,
            urlSession: URLSession(configuration: sessionConfig)
        )

        let repaired = await manager.repairMissingManifestKeysIfNeeded()
        #expect(repaired == 1)
        #expect(ChromeExtensionManager.manifestHasKeyField(at: validDir.path) == true)
        #expect(ChromeExtensionManager.manifestHasKeyField(at: spoofDir.path) == false)

        // Simulate post-restart process: pure content-script extension with `"key"` now passes without restart.
        let postRestartManager = ChromeExtensionManager(
            storageDirectoryURL: tempStorage,
            urlSession: URLSession(configuration: sessionConfig)
        )
        let repairedRecord = try #require(postRestartManager.extensionRecord(forID: validID))
        #expect(postRestartManager.requiresRestartToActivate(repairedRecord) == false)
    }

    // MARK: 7. AddressBarInputResolver `view-source:` Support & Dangerous Scheme Blocking

    @Test("AddressBarInputResolver preserves valid view-source:http(s) URLs and blocks nested or unsafe schemes")
    func addressBarViewSourceResolutionAndRejection() {
        let validHTTPS = "view-source:https://example.com/docs/index.html?lang=zh#top"
        let validUpperHTTP = "VIEW-SOURCE:http://localhost:8080/app"

        #expect(AddressBarInputResolver.isViewSourceURL(validHTTPS) == true)
        #expect(AddressBarInputResolver.resolve(validHTTPS) == validHTTPS)
        #expect(AddressBarInputResolver.displayTitle(for: validHTTPS) == "原始碼 - example.com")

        #expect(AddressBarInputResolver.isViewSourceURL(validUpperHTTP) == true)
        #expect(AddressBarInputResolver.resolve(validUpperHTTP) == "view-source:http://localhost:8080/app")
        #expect(AddressBarInputResolver.displayTitle(for: validUpperHTTP) == "原始碼 - localhost")

        let invalidViewSourceCandidates = [
            "view-source:",
            "view-source:view-source:https://example.com/",
            "view-source:file:///etc/passwd",
            "view-source:javascript:alert(1)",
            "view-source:data:text/html,<h1>hi</h1>",
            "view-source:vbscript:msgbox(1)",
            "view-source:prism://settings",
            "view-source:chrome://settings",
            "view-source:chrome-extension://nngceckbapebfimnlniiiahkandclblb/popup.html",
            "view-source:https://example.com/\0bad",
        ]

        for candidate in invalidViewSourceCandidates {
            #expect(AddressBarInputResolver.isViewSourceURL(candidate) == false)
            let resolved = AddressBarInputResolver.resolve(candidate)
            #expect(resolved.hasPrefix("https://www.google.com/search?q="))
        }
    }

    // MARK: 8. Bitwarden Dynamic-URL Extension & DevTools Shields Exemption

    @Test("chrome-extension:// dynamic UUID overlays and devtools:// URLs are unconditionally exempt from Shields interception")
    @MainActor
    func extensionAndDevToolsSchemesExemptFromShieldsInterception() {
        let config = PrismCefHostConfig(
            target_kind: .mainTab,
            target_id: nil,
            initial_url: nil,
            width: 1024,
            height: 768
        )
        guard let host = prism_cef_host_create(config) else {
            Issue.record("Failed to create PrismCefHostHandle")
            return
        }
        defer { prism_cef_host_destroy(host) }

        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            var callCount = 0
            func bump() {
                lock.lock()
                callCount += 1
                lock.unlock()
            }
            var value: Int {
                lock.lock()
                defer { lock.unlock() }
                return callCount
            }
        }
        let counter = CounterBox()
        let rawCtx = Unmanaged.passUnretained(counter).toOpaque()

        // Install an aggressive "block everything" interceptor.
        prism_cef_host_register_request_interceptor(
            host,
            { _, _, _, ctx in
                if let ctx {
                    Unmanaged<CounterBox>.fromOpaque(ctx).takeUnretainedValue().bump()
                }
                var decision = PrismNetworkInterceptDecision()
                decision.block = true
                return decision
            },
            rawCtx
        )
        defer { prism_cef_host_register_request_interceptor(host, nil, nil) }

        let exemptURLs = [
            "chrome-extension://7f4c9a12-3456-4bcd-8ef0-123456789abc/overlay/menu-list.html",
            "chrome-extension://7f4c9a12-3456-4bcd-8ef0-123456789abc/overlay/menu-button.html",
            "chrome-extension://nngceckbapebfimnlniiiahkandclblb/content/fido2-page-script.js",
            "devtools://devtools/bundled/inspector.html",
            "CHROME-EXTENSION://nngceckbapebfimnlniiiahkandclblb/popup/index.html",
            "chrome-untrusted://devtools/bundled/devtools_app.html",
        ]

        for url in exemptURLs {
            let decision = url.withCString { urlPtr in
                "https://github.com/login".withCString { srcPtr in
                    "sub_frame".withCString { typePtr in
                        prism_cef_host_evaluate_resource_request(host, urlPtr, srcPtr, typePtr)
                    }
                }
            }
            #expect(decision.block == false)
        }
        // None of the exempt extension/DevTools requests should even reach the Shields interceptor.
        #expect(counter.value == 0)

        // Regular third-party tracker URL MUST still be intercepted and blocked.
        let blockedDecision = "https://ads.example.com/tracker.js".withCString { urlPtr in
            "https://github.com/login".withCString { srcPtr in
                "script".withCString { typePtr in
                    prism_cef_host_evaluate_resource_request(host, urlPtr, srcPtr, typePtr)
                }
            }
        }
        #expect(blockedDecision.block == true)
        #expect(counter.value == 1)
    }

    // MARK: 9. CEF Preferences Whitelist, Font Families, Hardware Acceleration & Time-Ranged Clear

    @Test("CEF Preferences API enforces strict key whitelist, supports font families, hardware acceleration, and time-ranged clear")
    func cefPreferencesWhitelistFontsHardwareAccelAndBrowsingDataClearing() {
        defer { prism_cef_runtime_set_hardware_acceleration_enabled(true) }

        let allowedKeys = [
            "webkit.webprefs.default_font_size",
            "webkit.webprefs.fonts.standard.Zyyy",
            "profile.default_content_setting_values.javascript",
            "profile.default_content_setting_values.popups",
            "profile.cookie_controls_mode",
            "profile.block_third_party_cookies",
            "plugins.always_open_pdf_externally",
            "safebrowsing.enabled",
            "safebrowsing.enhanced",
            "dns_over_https.mode",
            "dns_over_https.templates",
            "enable_do_not_track",
            "credentials_enable_service",
            "credentials_enable_autosignin",
            "autofill.profile_enabled",
            "autofill.credit_card_enabled",
            "intl.accept_languages",
        ]
        for key in allowedKeys {
            let ok = key.withCString { prism_cef_runtime_is_allowed_pref_key($0) }
            #expect(ok == true)
        }

        let rejectedKeys = [
            "",
            "extensions.settings",
            "browser.custom_script",
            "webkit.webprefs.",
            "webkit.webprefs.a..b",
            "profile.default_content_setting_values.bad/key",
            "download.default_directory",
        ]
        for key in rejectedKeys {
            let ok = key.withCString { prism_cef_runtime_is_allowed_pref_key($0) }
            #expect(ok == false)
        }
        #expect(prism_cef_runtime_is_allowed_pref_key(nil) == false)

        #expect("enable_do_not_track".withCString { prism_cef_runtime_set_pref_bool($0, true) } == true)
        #expect("profile.cookie_controls_mode".withCString { prism_cef_runtime_set_pref_int($0, 1) } == true)
        #expect("dns_over_https.mode".withCString { keyPtr in
            "secure".withCString { valPtr in
                prism_cef_runtime_set_pref_string(keyPtr, valPtr)
            }
        } == true)
        #expect("extensions.settings".withCString { prism_cef_runtime_set_pref_bool($0, false) } == false)
        #expect("dns_over_https.mode".withCString { prism_cef_runtime_set_pref_string($0, nil) } == false)

        let fontSet = "SF Pro Text".withCString { stdPtr in
            "Times New Roman".withCString { serifPtr in
                "Helvetica Neue".withCString { sansPtr in
                    "SF Mono".withCString { fixedPtr in
                        prism_cef_runtime_set_font_families(stdPtr, serifPtr, sansPtr, fixedPtr)
                    }
                }
            }
        }
        #expect(fontSet == true)
        #expect(prism_cef_runtime_set_font_families(nil, nil, nil, nil) == false)

        #expect(prism_cef_runtime_is_hardware_acceleration_enabled() == true)
        prism_cef_runtime_set_hardware_acceleration_enabled(false)
        #expect(prism_cef_runtime_is_hardware_acceleration_enabled() == false)
        prism_cef_runtime_set_hardware_acceleration_enabled(true)
        #expect(prism_cef_runtime_is_hardware_acceleration_enabled() == true)

        // Safe no-op calls when runtime is not live.
        prism_cef_runtime_clear_browsing_data_since(true, true, 1_700_000_000_000)
        prism_cef_runtime_clear_browsing_data_since(true, false, 0)
        prism_cef_runtime_clear_browsing_data(false, true)
    }

    // MARK: 10. Context Menu Handler Bridge & Embedded DevTools Lifecycle

    @Test("Context menu callback bridge manages one-shot tokens and embedded DevTools tracks open/resize/close/teardown")
    @MainActor
    func contextMenuCallbackBridgeAndEmbeddedDevToolsLifecycle() {
        let config = PrismCefHostConfig(
            target_kind: .mainTab,
            target_id: nil,
            initial_url: nil,
            width: 1024,
            height: 768
        )
        guard let host = prism_cef_host_create(config) else {
            Issue.record("Failed to create PrismCefHostHandle")
            return
        }
        defer { prism_cef_host_destroy(host) }

        final class MenuCollector: @unchecked Sendable {
            var calls: [(UInt64, String)] = []
        }
        let collector = MenuCollector()
        let rawCtx = Unmanaged.passUnretained(collector).toOpaque()

        prism_cef_host_set_context_menu_callback(
            host,
            { _, token, payloadPtr, ctx in
                guard let ctx else { return }
                let target = Unmanaged<MenuCollector>.fromOpaque(ctx).takeUnretainedValue()
                target.calls.append((token, String(cString: payloadPtr)))
            },
            rawCtx
        )
        defer { prism_cef_host_set_context_menu_callback(host, nil, nil) }

        let syntheticJSON = #"{"x":120,"y":240,"extension_items":[{"command_id":49001,"title":"Bitwarden 密碼管理器"}]}"#
        var token1: UInt64 = 0
        let simulated1 = syntheticJSON.withCString { ptr in
            prism_cef_host_simulate_context_menu_for_testing(host, ptr, &token1)
        }
        #expect(simulated1 == true)
        #expect(token1 > 0)
        #expect(collector.calls.count == 1)
        #expect(collector.calls[0].0 == token1)
        #expect(collector.calls[0].1.contains("49001"))

        // Executing a token consumes it exactly once; second execution returns false.
        #expect(prism_cef_context_menu_execute_command(token1, 49001) == true)
        #expect(prism_cef_context_menu_execute_command(token1, 49001) == false)

        // Canceled token cannot be executed afterward.
        var token2: UInt64 = 0
        let simulated2 = syntheticJSON.withCString { ptr in
            prism_cef_host_simulate_context_menu_for_testing(host, ptr, &token2)
        }
        #expect(simulated2 == true)
        #expect(token2 > token1)
        prism_cef_context_menu_cancel(token2)
        #expect(prism_cef_context_menu_execute_command(token2, 49001) == false)

        // Focus ex API handles non-releasing subframe focus safely without crashing.
        prism_cef_host_set_focus_ex(host, false, false)
        prism_cef_host_set_focus_ex(host, true, true)
        prism_cef_host_print(host)

        // Embedded DevTools open / resize / close / reopen lifecycle.
        #expect(prism_cef_host_is_devtools_open(host) == false)
        let containerView = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 720))
        let rawContainer = Unmanaged.passUnretained(containerView).toOpaque()

        #expect(prism_cef_host_open_embedded_devtools(host, rawContainer, 480, 720, 120, 240) == true)
        #expect(prism_cef_host_is_devtools_open(host) == true)

        prism_cef_host_resize_embedded_devtools(host, 600, 720)
        #expect(prism_cef_host_is_devtools_open(host) == true)

        prism_cef_host_close_embedded_devtools(host)
        #expect(prism_cef_host_is_devtools_open(host) == false)

        // Re-open, then verify teardown cleans up embedded DevTools state and pending context menu tokens.
        var token3: UInt64 = 0
        #expect(syntheticJSON.withCString { prism_cef_host_simulate_context_menu_for_testing(host, $0, &token3) } == true)
        #expect(prism_cef_host_open_embedded_devtools(host, rawContainer, 480, 720, -1, -1) == true)
        #expect(prism_cef_host_is_devtools_open(host) == true)

        #expect(prism_cef_host_teardown_webcontents(host, nil) == true)
        #expect(prism_cef_host_is_devtools_open(host) == false)
        #expect(prism_cef_context_menu_execute_command(token3, 49001) == false)
    }

    // MARK: 11. Managed CEF Views Window Whitelist Regression (Anti-SIGTRAP)

    @Test("PrismAppDelegate whitelists managed CEF Chrome-runtime tab and OAuth popup identifiers while still blocking rogue Chromium windows")
    @MainActor
    func managedCefChromeTabAndOAuthWindowIdentifiersAreNeverSuppressedByGuard() {
        final class MockBridgedContentView: NSView {}

        func makeChromiumLikeWindow(identifier: String?) -> NSWindow {
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.isReleasedWhenClosed = false
            win.contentView = MockBridgedContentView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
            if let identifier {
                win.identifier = NSUserInterfaceItemIdentifier(identifier)
            }
            return win
        }

        let managedTabWindow = makeChromiumLikeWindow(identifier: "com.projectprism.cef.managed-chrome-tab")
        let managedOAuthWindow = makeChromiumLikeWindow(identifier: "com.projectprism.cef.managed-oauth-popup")
        let managedDevToolsWindow = makeChromiumLikeWindow(identifier: "com.projectprism.cef.managed-devtools")
        let undockedDevToolsWindow = makeChromiumLikeWindow(identifier: "com.projectprism.devtools.undocked-window")
        let rogueChromiumWindow = makeChromiumLikeWindow(identifier: nil)

        #expect(PrismAppDelegate.isUnexpectedChromiumWindow(managedTabWindow) == false)
        #expect(PrismAppDelegate.isUnexpectedChromiumWindow(managedOAuthWindow) == false)
        #expect(PrismAppDelegate.isUnexpectedChromiumWindow(managedDevToolsWindow) == false)
        #expect(PrismAppDelegate.isUnexpectedChromiumWindow(undockedDevToolsWindow) == false)
        #expect(PrismAppDelegate.isUnexpectedChromiumWindow(rogueChromiumWindow) == true)
    }
}
