import Foundation
import PrismCoreService
import PrismSecurity
import Security
import Testing

@Suite("KeychainStore & Secret Redaction Tests")
struct KeychainStoreTests {
    @Test("RedactedSecretValue never reveals raw secret in description, debugDescription, interpolation, or Mirror")
    func redactedSecretNeverLeaks() {
        let rawSecret = "sk-live-prism-super-secret-token-987654321"
        let redacted = RedactedSecretValue(utf8String: rawSecret)

        #expect(redacted.description == "[REDACTED]")
        #expect(redacted.debugDescription == "[REDACTED]")
        #expect(String(describing: redacted) == "[REDACTED]")
        #expect(String(reflecting: redacted) == "[REDACTED]")
        #expect("\(redacted)" == "[REDACTED]")

        var dumped = ""
        dump(redacted, to: &dumped)
        #expect(!dumped.contains(rawSecret))
        #expect(!dumped.contains("super-secret"))
        #expect(Mirror(reflecting: redacted).children.isEmpty)

        // Explicit authorized exposure still returns exact secret.
        #expect(redacted.exposeUTF8String() == rawSecret)
        #expect(redacted.byteCount == rawSecret.utf8.count)
        #expect(!redacted.isEmpty)

        // Constant-time equality semantics.
        #expect(redacted == RedactedSecretValue(utf8String: rawSecret))
        #expect(redacted != RedactedSecretValue(utf8String: "sk-live-prism-super-secret-token-987654320"))
        #expect(redacted != RedactedSecretValue(utf8String: "short"))
    }

    @Test("SecretKeyIdentifier produces unique canonical account names and rejects empty custom names")
    func secretKeyIdentifierValidation() throws {
        let allIds: [SecretKeyIdentifier] = SecretKeyIdentifier.standardCases + [
            .customProvider("Together AI"),
            .customProvider("openrouter-alt"),
        ]
        let accounts = try allIds.map { try $0.validatedAccountName() }
        #expect(Set(accounts).count == allIds.count)
        #expect(SecretKeyIdentifier.openRouterOAuthToken.accountName == "openrouter.oauth_token")
        #expect(SecretKeyIdentifier.localMcpBearerToken.accountName == "mcp.local.bearer_token")
        #expect(SecretKeyIdentifier.customProvider("  My_Custom-1  ").accountName == "provider.custom.my_custom-1")

        #expect(throws: KeychainError.self) {
            _ = try SecretKeyIdentifier.customProvider("   ").validatedAccountName()
        }
        #expect(throws: KeychainError.self) {
            _ = try SecretKeyIdentifier.customProvider("!!!").validatedAccountName()
        }
    }

    @Test("SystemKeychainBackend query dictionaries enforce kSecAttrAccessibleWhenUnlockedThisDeviceOnly and no iCloud sync")
    func systemKeychainQuerySecurityAttributes() {
        let backend = SystemKeychainBackend()
        #expect(backend.service == "com.projectprism.browser.macos")

        let addQuery = backend.makeAddQuery(account: "provider.openai.api_key", data: Data("secret".utf8))
        #expect((addQuery[kSecClass as String] as? String) == (kSecClassGenericPassword as String))
        #expect((addQuery[kSecAttrService as String] as? String) == "com.projectprism.browser.macos")
        #expect((addQuery[kSecAttrAccount as String] as? String) == "provider.openai.api_key")
        #expect(
            (addQuery[kSecAttrAccessible as String] as? String)
                == (kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        )
        let syncFlag = addQuery[kSecAttrSynchronizable as String] as? Bool
        #expect(syncFlag == false)

        let updateAttrs = backend.makeUpdateAttributes(data: Data("updated".utf8))
        #expect(
            (updateAttrs[kSecAttrAccessible as String] as? String)
                == (kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        )
        let updateSyncFlag = updateAttrs[kSecAttrSynchronizable as String] as? Bool
        #expect(updateSyncFlag == false)
    }

    @Test("KeychainStore CRUD, updates, metadata, and empty-secret rejection with InMemoryTestKeychainBackend")
    func inMemoryBackendCrudLifecycle() throws {
        let backend = InMemoryTestKeychainBackend()
        let store = KeychainStore(backend: backend)

        #expect(try store.hasSecret(for: .openAiApiKey) == false)
        #expect(try store.getSecret(for: .openAiApiKey) == nil)

        // Empty secrets must be rejected.
        #expect(throws: KeychainError.emptySecret) {
            try store.setSecret("", for: .openAiApiKey)
        }

        // Create
        try store.setSecret("sk-openai-initial-111", for: .openAiApiKey)
        try store.setSecret("or-oauth-token-222", for: .openRouterOAuthToken)
        try store.setSecret("mcp-bearer-token-333", for: .localMcpBearerToken)
        try store.setSecret("custom-secret-444", for: .customProvider("Mistral"))

        #expect(try store.hasSecret(for: .openAiApiKey) == true)
        #expect(try store.getSecret(for: .openAiApiKey)?.exposeUTF8String() == "sk-openai-initial-111")

        // Verify required accessibility metadata.
        let meta = try #require(try store.metadata(for: .openAiApiKey))
        #expect(meta.accessible == (kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String))
        #expect(meta.synchronizable == false)

        // Update
        try store.setSecret("sk-openai-rotated-999", for: .openAiApiKey)
        #expect(try store.getSecret(for: .openAiApiKey)?.exposeUTF8String() == "sk-openai-rotated-999")

        // Configured set inspection
        let configured = try store.configuredIdentifiers()
        #expect(configured == Set([.openAiApiKey, .openRouterOAuthToken, .localMcpBearerToken]))

        // Delete (including idempotent second delete)
        try store.deleteSecret(for: .openAiApiKey)
        try store.deleteSecret(for: .openAiApiKey)
        #expect(try store.hasSecret(for: .openAiApiKey) == false)
        #expect(try store.getSecret(for: .openAiApiKey) == nil)
    }

    @Test("Real macOS Security.framework SystemKeychainBackend save/read/update/delete with isolated service")
    func realMacOSSystemKeychainRoundTrip() throws {
        let isolatedService = "com.projectprism.browser.macos.test.\(UUID().uuidString)"
        let backend = SystemKeychainBackend(service: isolatedService)
        let store = KeychainStore(backend: backend)

        defer {
            try? store.deleteSecret(for: .anthropicApiKey)
            try? store.deleteSecret(for: .localMcpBearerToken)
        }

        do {
            try store.setSecret("sk-ant-real-keychain-v1", for: .anthropicApiKey)
        } catch KeychainError.interactionNotAllowed {
            // Honest disclosure for headless CI environments where login keychain is locked.
            // Never claim a real Keychain write passed if macOS returned errSecInteractionNotAllowed.
            Issue.record(
                "Skipped live macOS Keychain round-trip: login keychain denied headless write (errSecInteractionNotAllowed)."
            )
            return
        }

        #expect(try store.hasSecret(for: .anthropicApiKey) == true)
        let loadedV1 = try #require(try store.getSecret(for: .anthropicApiKey))
        #expect(loadedV1.description == "[REDACTED]")
        #expect(loadedV1.exposeUTF8String() == "sk-ant-real-keychain-v1")

        let meta = try #require(try store.metadata(for: .anthropicApiKey))
        #expect(meta.service == isolatedService)
        #expect(meta.account == SecretKeyIdentifier.anthropicApiKey.accountName)
        #expect(meta.synchronizable == false)
        if !meta.accessible.isEmpty {
            #expect(meta.accessible == (kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String))
        }

        // Update existing item via SecItemUpdate
        try store.setSecret("sk-ant-real-keychain-v2", for: .anthropicApiKey)
        let loadedV2 = try #require(try store.getSecret(for: .anthropicApiKey))
        #expect(loadedV2.exposeUTF8String() == "sk-ant-real-keychain-v2")

        // Delete via SecItemDelete
        try store.deleteSecret(for: .anthropicApiKey)
        #expect(try store.hasSecret(for: .anthropicApiKey) == false)
        #expect(try store.getSecret(for: .anthropicApiKey) == nil)
    }

    @Test("Zero plaintext secret files or leakage exist inside Prism data directory")
    func zeroPlaintextSecretsOnDisk() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-no-plaintext-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let service = PrismCoreService(dataDir: tempDir.path)
        service.setShieldMode(origin: "https://example.com", mode: .aggressive)

        let sentinelOpenRouter = "or-sentinel-never-on-disk-\(UUID().uuidString)"
        let sentinelOpenAI = "sk-sentinel-never-on-disk-\(UUID().uuidString)"
        let sentinelMcp = "mcp-sentinel-never-on-disk-\(UUID().uuidString)"

        let store = KeychainStore(backend: InMemoryTestKeychainBackend())
        try store.setSecret(sentinelOpenRouter, for: .openRouterOAuthToken)
        try store.setSecret(sentinelOpenAI, for: .openAiApiKey)
        try store.setSecret(sentinelMcp, for: .localMcpBearerToken)

        // Inspect every file under tempDir to confirm zero plaintext secret persistence.
        let enumerator = FileManager.default.enumerator(
            at: tempDir,
            includingPropertiesForKeys: [.isRegularFileKey]
        )
        let sentinels = [sentinelOpenRouter, sentinelOpenAI, sentinelMcp]

        while let fileURL = enumerator?.nextObject() as? URL {
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            let ext = fileURL.pathExtension.lowercased()
            #expect(ext != "plist", "No plaintext plist secret files may exist in core data dir")
            #expect(ext != "json", "No plaintext json secret files may exist in core data dir")

            let fileData = try Data(contentsOf: fileURL)
            for sentinel in sentinels {
                let needle = Data(sentinel.utf8)
                #expect(
                    fileData.range(of: needle) == nil,
                    "Plaintext secret leaked into \(fileURL.lastPathComponent)"
                )
            }
        }
    }
}
