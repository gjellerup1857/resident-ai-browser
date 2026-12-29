import Foundation
import PrismAppCore
import PrismSecurity
import Testing

@Suite("Session Bridge Discovery File Ownership & Self-Healing Guard Tests", .serialized)
@MainActor
struct SessionBridgeDiscoveryGuardTests {
    // MARK: - Helpers

    private func makeIsolatedDiscoveryFileURL(prefix: String) throws -> (tempDir: URL, discoveryURL: URL) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        let discoveryURL = tempDir.appendingPathComponent("session_bridge.json", isDirectory: false)
        return (tempDir, discoveryURL)
    }

    private func readDiscoveryJSON(at url: URL) throws -> (url: String, token: String, permissions: Int) {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let perms = try #require(attrs[.posixPermissions] as? NSNumber).intValue & 0o777
        let data = try Data(contentsOf: url)
        let json = try #require(
            try JSONSerialization.jsonObject(with: data) as? [String: String]
        )
        let parsedURL = try #require(json["url"])
        let parsedToken = try #require(json["token"])
        return (parsedURL, parsedToken, perms)
    }

    // MARK: - 1. Ownership-Checked Cleanup

    @Test("Stopping an older session bridge instance never deletes a newer live instance's session_bridge.json")
    func ownershipCheckedCleanupProtectsNewerInstanceDiscoveryFile() async throws {
        let (tempDir, discoveryURL) = try makeIsolatedDiscoveryFileURL(prefix: "prism-bridge-ownership")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let serverA = AuthenticatedSessionBridgeServer()
        let serverB = AuthenticatedSessionBridgeServer()
        defer {
            serverA.stop()
            serverB.stop()
        }

        // 1. Start instance A and verify it owns the discovery file.
        let statusA = try await serverA.start(port: 0, discoveryFileURL: discoveryURL)
        let tokenA = try #require(serverA.redactedBearerToken?.exposeUTF8String())
        #expect(serverA.isRunning == true)
        #expect(FileManager.default.fileExists(atPath: discoveryURL.path) == true)
        let fileAfterA = try readDiscoveryJSON(at: discoveryURL)
        #expect(fileAfterA.url == statusA.baseURLString)
        #expect(fileAfterA.token == tokenA)
        #expect(fileAfterA.permissions == 0o600)

        // 2. Start instance B targeting the same discovery file, overwriting it with B's port & token.
        let statusB = try await serverB.start(port: 0, discoveryFileURL: discoveryURL)
        let tokenB = try #require(serverB.redactedBearerToken?.exposeUTF8String())
        #expect(serverB.isRunning == true)
        #expect(statusB.port != statusA.port)
        #expect(statusB.baseURLString != statusA.baseURLString)
        #expect(tokenB != tokenA)

        let fileAfterB = try readDiscoveryJSON(at: discoveryURL)
        #expect(fileAfterB.url == statusB.baseURLString)
        #expect(fileAfterB.token == tokenB)
        #expect(fileAfterB.permissions == 0o600)

        // 3. Stop older instance A -> discovery file MUST remain intact with B's url and token.
        serverA.stop()
        #expect(serverA.isRunning == false)
        #expect(FileManager.default.fileExists(atPath: discoveryURL.path) == true)

        let fileAfterAStop = try readDiscoveryJSON(at: discoveryURL)
        #expect(fileAfterAStop.url == statusB.baseURLString)
        #expect(fileAfterAStop.token == tokenB)
        #expect(fileAfterAStop.permissions == 0o600)

        // 4. Stop owning instance B -> discovery file MUST now be cleanly removed.
        serverB.stop()
        #expect(serverB.isRunning == false)
        #expect(FileManager.default.fileExists(atPath: discoveryURL.path) == false)
    }

    // MARK: - 2. Self-Healing Discovery File

    @Test("ensureDiscoveryFilePresentIfRunning restores deleted, overwritten, or insecure-mode discovery files atomically with 0600")
    func selfHealingRestoresMissingOrDriftedDiscoveryFileWith0600() async throws {
        let (tempDir, discoveryURL) = try makeIsolatedDiscoveryFileURL(prefix: "prism-bridge-selfheal")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let serverA = AuthenticatedSessionBridgeServer()
        defer { serverA.stop() }

        // Stopped server must return false and never materialize a file.
        #expect(serverA.ensureDiscoveryFilePresentIfRunning() == false)
        #expect(FileManager.default.fileExists(atPath: discoveryURL.path) == false)

        // 1. Start instance A.
        let statusA = try await serverA.start(port: 0, discoveryFileURL: discoveryURL)
        let tokenA = try #require(serverA.redactedBearerToken?.exposeUTF8String())
        #expect(serverA.isRunning == true)

        // Healthy file passes verification cleanly.
        #expect(serverA.ensureDiscoveryFilePresentIfRunning() == true)

        // 2. Delete the discovery file externally -> self-heal must restore it with 0600 and exact url/token.
        try FileManager.default.removeItem(at: discoveryURL)
        #expect(FileManager.default.fileExists(atPath: discoveryURL.path) == false)

        let healedAfterDelete = serverA.ensureDiscoveryFilePresentIfRunning()
        #expect(healedAfterDelete == true)
        #expect(FileManager.default.fileExists(atPath: discoveryURL.path) == true)

        let restoredAfterDelete = try readDiscoveryJSON(at: discoveryURL)
        #expect(restoredAfterDelete.permissions == 0o600)
        #expect(restoredAfterDelete.url == statusA.baseURLString)
        #expect(restoredAfterDelete.token == tokenA)

        // 3. Overwrite with stale/foreign JSON -> self-heal must restore A's live url/token and 0600.
        let stalePayload = Data(#"{"url":"http://127.0.0.1:1","token":"stale-foreign-token"}"#.utf8)
        try stalePayload.write(to: discoveryURL, options: .atomic)

        let healedAfterDrift = serverA.ensureDiscoveryFilePresentIfRunning()
        #expect(healedAfterDrift == true)

        let restoredAfterDrift = try readDiscoveryJSON(at: discoveryURL)
        #expect(restoredAfterDrift.permissions == 0o600)
        #expect(restoredAfterDrift.url == statusA.baseURLString)
        #expect(restoredAfterDrift.token == tokenA)

        // 4. Weaken permissions to 0644 -> self-heal must re-create strict 0600 file.
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o644))],
            ofItemAtPath: discoveryURL.path
        )
        let healedAfterChmod = serverA.ensureDiscoveryFilePresentIfRunning()
        #expect(healedAfterChmod == true)

        let restoredAfterChmod = try readDiscoveryJSON(at: discoveryURL)
        #expect(restoredAfterChmod.permissions == 0o600)
        #expect(restoredAfterChmod.url == statusA.baseURLString)
        #expect(restoredAfterChmod.token == tokenA)

        // 5. After stop(), discovery file is cleaned up and ensureDiscoveryFilePresentIfRunning returns false.
        serverA.stop()
        #expect(FileManager.default.fileExists(atPath: discoveryURL.path) == false)
        #expect(serverA.ensureDiscoveryFilePresentIfRunning() == false)
        #expect(FileManager.default.fileExists(atPath: discoveryURL.path) == false)
    }
}
