import AppKit
import Foundation
import PrismAppCore
import PrismCoreService
import PrismSecurity
import Security
import Testing

@Suite("GUARD RELAXED Badge Linkage & Zero-Plaintext Keychain Settings Tests")
@MainActor
struct SecurityGuardAndSettingsTests {
    @Test("GUARD RELAXED badge reacts accurately to Touch ID denial, approval, manual restore, and window-close auto-revert")
    func guardRelaxedBadgeSynchronizesAcrossWindows() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-guard-badge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let center = NotificationCenter()
        let authEvaluator = StubHumanAuthEvaluator(
            canEvaluate: true,
            outcome: .denied(reason: "User cancelled Touch ID")
        )
        let authGate = LocalAuthGate(evaluator: authEvaluator)
        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let coreService = PrismCoreService(dataDir: tempDir.path)

        let windowManager = WindowManager(
            coreService: coreService,
            keychainStore: keychain,
            authGate: authGate,
            preferencesStore: nil,
            notificationCenter: center
        )
        defer { windowManager.closeAllWindows() }

        let win1 = windowManager.openNewWindow(initialURL: "https://example.com", show: false)
        let win2 = windowManager.openNewWindow(initialURL: "https://swift.org", show: false)
        let settingsController = windowManager.openSettings(selecting: .security, show: false)
        let settingsVM = settingsController.viewModel

        // Safe-by-Default: badge must start hidden on every open window.
        #expect(coreService.isGuardRelaxed() == false)
        #expect(win1.isGuardRelaxedBadgeVisible == false)
        #expect(win2.isGuardRelaxedBadgeVisible == false)

        // Prepare a relaxed Security Expert Mode policy.
        let relaxedConfig = SecurityPolicyConfig(
            zeroAiDomainsEnabled: false,
            userAllowlistDomains: ["staging.bank.local"],
            redActionPolicy: .expertAutoApprove,
            crossPaneTaintTrackingEnabled: false,
            maxAgentSteps: 50,
            autoRevertMinutes: 30,
            autoRevertOnWindowClose: true
        )

        // 1. Denied Touch ID MUST reject the mutation and keep GUARD RELAXED hidden.
        settingsVM.draftPolicy = relaxedConfig
        let deniedApplied = await settingsVM.applySecurityPolicy(reason: "Test Touch ID denial")
        #expect(deniedApplied == false)
        #expect(authEvaluator.evaluationCount == 1)
        #expect(coreService.isGuardRelaxed() == false)
        #expect(win1.isGuardRelaxedBadgeVisible == false)
        #expect(win2.isGuardRelaxedBadgeVisible == false)
        #expect(settingsVM.draftPolicy == .safeDefault)

        // 2. Approved Touch ID applies the relaxed policy and reveals GUARD RELAXED on ALL windows.
        authEvaluator.setOutcome(.authenticated)
        settingsVM.draftPolicy = relaxedConfig
        let approvedApplied = await settingsVM.applySecurityPolicy(reason: "Authorize security test session")
        #expect(approvedApplied == true)
        #expect(authEvaluator.evaluationCount == 2)
        #expect(coreService.isGuardRelaxed() == true)
        #expect(win1.isGuardRelaxedBadgeVisible == true)
        #expect(win2.isGuardRelaxedBadgeVisible == true)

        // 3. Closing window 1 triggers `autoRevertOnWindowClose`, reverting policy and hiding badge on window 2.
        win1.performCleanupOnClose()
        #expect(windowManager.windowCount == 1)
        #expect(coreService.isGuardRelaxed() == false)
        #expect(win2.isGuardRelaxedBadgeVisible == false)

        // 4. Re-relax and verify explicit "Restore Safe Defaults" immediately clears GUARD RELAXED.
        settingsVM.draftPolicy = relaxedConfig
        #expect(await settingsVM.applySecurityPolicy(reason: "Re-enable expert mode") == true)
        #expect(win2.isGuardRelaxedBadgeVisible == true)

        settingsVM.restoreSafeDefaults()
        #expect(coreService.isGuardRelaxed() == false)
        #expect(win2.isGuardRelaxedBadgeVisible == false)
    }

    @Test("Settings AI provider keys read/write strictly through KeychainStore with zero plaintext files on disk")
    func settingsKeysUseKeychainStoreWithZeroPlaintextOnDisk() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-settings-keys-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coreService = PrismCoreService(dataDir: tempDir.path)
        let inMemoryBackend = InMemoryTestKeychainBackend()
        let keychain = PrismKeychainStore(backend: inMemoryBackend)
        let settingsVM = SettingsViewModel(
            coreService: coreService,
            keychainStore: keychain,
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            preferencesStore: nil
        )

        let secretFixtures: [(SecretKeyIdentifier, String)] = [
            (.openRouterOAuthToken, "sk-or-v1-test-openrouter-secret-999111"),
            (.openAiApiKey, "sk-proj-test-openai-secret-222333"),
            (.anthropicApiKey, "sk-ant-test-anthropic-secret-444555"),
            (.geminiApiKey, "AIzaSyTestGeminiSecret666777"),
            (.deepSeekApiKey, "sk-deepseek-test-secret-888999"),
            (.groqApiKey, "gsk_test_groq_secret_000111"),
        ]

        for (identifier, secret) in secretFixtures {
            settingsVM.draftInputs[identifier] = secret
            #expect(settingsVM.saveDraftSecret(for: identifier) == true)
            // Draft input MUST be cleared immediately after saving so plaintext never lingers in UI state.
            #expect(settingsVM.draftInputs[identifier] == "")
            #expect(settingsVM.isSecretConfigured(identifier) == true)

            let stored = try keychain.getSecret(for: identifier)
            #expect(stored?.exposeUTF8String() == secret)
            #expect(String(describing: try #require(stored)) == RedactedSecretValue.redactedPlaceholder)
        }

        // Verify Ollama endpoint validation rejects embedded credentials and accepts local URL.
        #expect(settingsVM.saveOllamaEndpoint("http://user:secretpass@127.0.0.1:11434") == false)
        #expect(settingsVM.saveOllamaEndpoint("http://localhost:11434") == true)
        #expect(settingsVM.ollamaEndpoint == "http://localhost:11434")

        // Verify clearing a key removes it cleanly from KeychainStore.
        #expect(settingsVM.clearSecret(for: .openAiApiKey) == true)
        #expect(settingsVM.isSecretConfigured(.openAiApiKey) == false)
        #expect(try keychain.getSecret(for: .openAiApiKey) == nil)

        // Scan every file in `tempDir` to guarantee ZERO plaintext secrets ever touched disk.
        if let enumerator = FileManager.default.enumerator(at: tempDir, includingPropertiesForKeys: nil) {
            for case let fileURL as URL in enumerator {
                if let rawBytes = try? Data(contentsOf: fileURL) {
                    let content = String(decoding: rawBytes, as: UTF8.self)
                    for (_, secret) in secretFixtures {
                        #expect(!content.contains(secret), "Plaintext secret leaked to disk file \(fileURL.path)")
                    }
                }
            }
        }

        // Also validate real macOS SystemKeychainBackend via SettingsViewModel in an isolated UUID service.
        let isolatedService = "com.projectprism.browser.macos.apptest.\(UUID().uuidString)"
        let realKeychain = PrismKeychainStore.system(service: isolatedService)
        let realSettingsVM = SettingsViewModel(
            coreService: coreService,
            keychainStore: realKeychain,
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            preferencesStore: nil
        )
        defer { try? realKeychain.deleteSecret(for: .openRouterOAuthToken) }

        let probeToken = "sk-or-v1-live-keychain-probe-\(UUID().uuidString)"
        let savedToRealKeychain = realSettingsVM.saveSecret(probeToken, for: .openRouterOAuthToken)
        if savedToRealKeychain {
            #expect(realSettingsVM.isSecretConfigured(.openRouterOAuthToken) == true)
            let fetched = try realKeychain.getSecret(for: .openRouterOAuthToken)
            #expect(fetched?.exposeUTF8String() == probeToken)
            let meta = try #require(try realKeychain.metadata(for: .openRouterOAuthToken))
            #expect(meta.service == isolatedService)
            #expect(meta.account == SecretKeyIdentifier.openRouterOAuthToken.accountName)
            #expect(meta.synchronizable == false)
            if !meta.accessible.isEmpty {
                #expect(meta.accessible == SystemKeychainBackend.requiredAccessibility)
            }
            let backend = SystemKeychainBackend(service: isolatedService)
            let addQuery = backend.makeAddQuery(
                account: SecretKeyIdentifier.openRouterOAuthToken.accountName,
                data: Data(probeToken.utf8)
            )
            #expect((addQuery[kSecAttrAccessible as String] as? String) == SystemKeychainBackend.requiredAccessibility)
            #expect(realSettingsVM.clearSecret(for: .openRouterOAuthToken) == true)
        } else {
            // Honest reporting if running in a locked/headless macOS Keychain session.
            print("[PrismAppTests] Live SystemKeychainBackend skipped due to environment error: \(realSettingsVM.keyErrorMessage ?? "unknown")")
            #expect(realSettingsVM.keyErrorMessage != nil)
        }
    }
}
