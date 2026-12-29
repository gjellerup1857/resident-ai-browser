import AppKit
import Foundation
import PrismAppCore
import PrismCoreService
import PrismSecurity
import Security
import SwiftUI
import Testing

@Suite("GUARD RELAXED Badge Linkage, Zero-Plaintext Keychain & Full Settings Parity Tests")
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

    @Test("All Brave-parity settings dropdowns persist to BrowserPreferencesStore, broadcast live notifications, and reset safely without touching Keychain")
    func settingsAllDropdownPreferencesPersistAndBroadcast() throws {
        _ = NSApplication.shared
        let suiteName = "com.projectprism.tests.settings-parity.\(UUID().uuidString)"
        let prefs = try #require(UserDefaults(suiteName: suiteName))
        defer { prefs.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let coreService = PrismCoreService(dataDir: ":memory:")
        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let authGate = LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated))

        var receivedNotifications: [Notification.Name] = []
        var lastLanguageCSV: String?
        var lastInterfaceLang: String?
        var lastDnsEndpoint: String?
        var lastDefaultEngineRaw: String?

        let observedNames: [Notification.Name] = [
            BrowserPreferencesBroadcast.didChangeStartupBehaviorNotification,
            BrowserPreferencesBroadcast.didChangeThemeModeNotification,
            BrowserPreferencesBroadcast.didChangeDefaultZoomNotification,
            BrowserPreferencesBroadcast.didChangeSidePanelPreferencesNotification,
            BrowserPreferencesBroadcast.didChangeHomeButtonDestinationNotification,
            BrowserPreferencesBroadcast.didChangeContentPreferencesNotification,
            BrowserPreferencesBroadcast.didChangeSitePermissionsNotification,
            BrowserPreferencesBroadcast.didChangeShieldsPreferencesNotification,
            BrowserPreferencesBroadcast.didChangePrivacyPreferencesNotification,
            BrowserPreferencesBroadcast.didChangeSearchEnginesNotification,
            BrowserPreferencesBroadcast.didChangeLanguagesNotification,
            BrowserPreferencesBroadcast.didChangeAccessibilityPreferencesNotification,
            BrowserPreferencesBroadcast.didChangeSystemPreferencesNotification,
            BrowserPreferencesBroadcast.didRequestClearBrowsingDataNotification,
        ]

        var tokens: [NSObjectProtocol] = []
        for name in observedNames {
            let token = center.addObserver(forName: name, object: nil, queue: nil) { note in
                let notifName = note.name
                let csvValue = note.userInfo?[BrowserPreferencesBroadcast.acceptLanguageCSVUserInfoKey] as? String
                let interfaceLangValue = note.userInfo?[BrowserPreferencesBroadcast.interfaceDisplayLanguageUserInfoKey] as? String
                let dnsEndpointValue = note.userInfo?[BrowserPreferencesBroadcast.dnsOverHttpsEndpointUserInfoKey] as? String
                let defaultEngineRawValue = note.userInfo?[BrowserPreferencesBroadcast.defaultExtendedSearchEngineUserInfoKey] as? String
                MainActor.assumeIsolated {
                    receivedNotifications.append(notifName)
                    if notifName == BrowserPreferencesBroadcast.didChangeLanguagesNotification {
                        lastLanguageCSV = csvValue
                        lastInterfaceLang = interfaceLangValue
                    }
                    if notifName == BrowserPreferencesBroadcast.didChangePrivacyPreferencesNotification {
                        lastDnsEndpoint = dnsEndpointValue
                    }
                    if notifName == BrowserPreferencesBroadcast.didChangeSearchEnginesNotification {
                        lastDefaultEngineRaw = defaultEngineRawValue
                    }
                }
            }
            tokens.append(token)
        }
        defer {
            for token in tokens {
                center.removeObserver(token)
            }
        }

        let vm = SettingsViewModel(
            coreService: coreService,
            keychainStore: keychain,
            authGate: authGate,
            preferencesStore: prefs,
            notificationCenter: center
        )
        defer { vm.stopLocalMcpServer() }

        // Save a Keychain secret and website password before mutating & resetting preferences.
        #expect(vm.saveSecret("sk-or-keep-safe-after-reset", for: .openRouterOAuthToken) == true)
        let savedPwd = try #require(vm.saveWebsitePassword(origin: "https://example.com", username: "dev", password: "SecretPassword!"))

        // 1. Get Started -> Startup behavior (3 options + specific pages URL list)
        #expect(StartupPageBehavior.allCases == [.newTab, .continueLastSession, .specificPages])
        #expect(StartupPageBehavior.continueWhereLeftOff == .continueLastSession)
        vm.setStartupBehavior(.specificPages)
        #expect(vm.addStartupSpecificURL("javascript:alert(1)") == false)
        #expect(vm.migrationErrorMessage != nil)
        vm.dismissMigrationError()
        #expect(vm.migrationErrorMessage == nil)
        #expect(vm.addStartupSpecificURL("github.com") == true)
        #expect(vm.addStartupSpecificURL("https://swift.org") == true)
        #expect(vm.startupSpecificURLs == ["https://github.com", "https://swift.org"])

        // 2. Appearance -> Theme, 17-step Zoom, 5-step Font Size, Side Panel Behavior & Position, Home Destination
        #expect(BrowserPreferencesStore.supportedZoomPercents == [
            25, 33, 50, 67, 75, 80, 90, 100, 110, 125, 150, 175, 200, 250, 300, 400, 500,
        ])
        vm.setThemeMode(.dark)
        vm.setDefaultPageZoomPercent(175)
        vm.setFontSizePreset(.large)
        #expect(vm.defaultFontSizePt == 20)
        vm.setSidePanelDisplayBehavior(.onHover)
        vm.setSidePanelPosition(.left)
        vm.setShowHomeButton(true)
        vm.setHomeButtonDestination(.customURL)
        #expect(vm.setHomeButtonCustomURL("developer.apple.com") == true)
        #expect(vm.homeButtonCustomURL == "https://developer.apple.com")

        // 3. Content -> Font family, Autoplay, PDF mode, 5 Site Permissions
        vm.setDefaultFontFamily(.pingFangTC)
        vm.setMediaAutoplayPolicy(.blockAll)
        vm.setPdfViewingMode(.download)
        #expect(vm.builtInPdfViewerEnabled == false)
        vm.setLocationPermission(.block)
        vm.setCameraPermission(.block)
        vm.setMicrophonePermission(.ask)
        vm.setNotificationsPermission(.block)
        vm.setClipboardPermission(.block)

        // 4. Shields -> 3-tier Trackers/Ads, 3-tier HTTPS, 3-option Cookies, 3-tier Fingerprinting, Scripts
        vm.setDefaultShieldLevel(.aggressive)
        vm.setHttpsUpgradeLevel(.strict)
        #expect(vm.upgradeHttpsEnabled == true)
        vm.setCookieBlockingLevel("封鎖全部")
        vm.setFingerprintingBlockingLevel(.strict)
        #expect(vm.blockFingerprintingEnabled == true)
        vm.setBlockScriptsByDefault(true)

        // 5. Privacy & Security -> Clear Browsing Data (5 ranges + 4 toggles), Safe Browsing, DNS over HTTPS
        #expect(ClearBrowsingDataOptions.timeRangePresets.count == 5)
        var didClearDownloads = false
        vm.onClearDownloadHistory = { didClearDownloads = true }
        let clearOutcome = vm.performClearBrowsingData(
            ClearBrowsingDataOptions(
                clearHistory: false,
                clearCookies: false,
                clearCache: false,
                clearDownloadHistory: true,
                timeRangeHours: 672
            )
        )
        #expect(didClearDownloads == true)
        #expect(clearOutcome.clearedDownloadHistory == true)
        vm.setSafeBrowsingLevel(.enhanced)
        #expect(vm.safeBrowsingProtectionEnabled == true)
        vm.setDnsOverHttpsProvider(.cloudflare)
        #expect(lastDnsEndpoint == "https://cloudflare-dns.com/dns-query")

        // 6. Search Engines -> 8 engines independently for Normal & Private Windows
        #expect(ExtendedSearchEngine.allCases == [
            .google, .duckDuckGo, .braveSearch, .bing, .yahoo, .ecosia, .kagi, .startpage,
        ])
        vm.setSelectedSearchEngine(.kagi)
        vm.setSelectedPrivateSearchEngine(.braveSearch)
        #expect(lastDefaultEngineRaw == "kagi")
        #expect(ExtendedSearchEngine.kagi.searchURL(for: "swift").hasPrefix("https://kagi.com/search?q="))

        // 7. Languages -> Interface display language promotes code to preferredLanguages[0] & broadcasts live
        vm.setInterfaceDisplayLanguage(.jaJP)
        #expect(vm.interfaceDisplayLanguage == .jaJP)
        #expect(vm.preferredLanguages.first == "ja-JP")
        #expect(lastInterfaceLang == "ja-JP")
        #expect(lastLanguageCSV?.hasPrefix("ja-JP") == true)
        vm.setOfferPageTranslation(false)

        // 8. Accessibility -> High Contrast, Live Captions, Caption Text Size, Min Font Size
        vm.setHighContrastEnabled(true)
        vm.setLiveCaptionsEnabled(true)
        vm.setCaptionTextSize(.extraLarge)
        vm.setMinimumFontSizePt(18)

        // 9. System -> Background & Hardware Acceleration
        vm.setContinueRunningInBackground(true)
        vm.setHardwareAccelerationEnabled(false)

        // Every broadcast channel must have fired.
        for name in observedNames {
            #expect(receivedNotifications.contains(name), "Missing broadcast notification: \(name.rawValue)")
        }

        // Verify 100% persistence by initializing a fresh ViewModel from the same UserDefaults suite.
        let reloaded = SettingsViewModel(
            coreService: coreService,
            keychainStore: keychain,
            authGate: authGate,
            preferencesStore: prefs,
            notificationCenter: center
        )
        defer { reloaded.stopLocalMcpServer() }

        #expect(reloaded.startupBehavior == .specificPages)
        #expect(reloaded.startupSpecificURLs == ["https://github.com", "https://swift.org"])
        #expect(reloaded.themeMode == .dark)
        #expect(reloaded.defaultPageZoomPercent == 175)
        #expect(reloaded.fontSizePreset == .large)
        #expect(reloaded.defaultFontSizePt == 20)
        #expect(reloaded.sidePanelDisplayBehavior == .onHover)
        #expect(reloaded.sidePanelPosition == .left)
        #expect(reloaded.homeButtonDestination == .customURL)
        #expect(reloaded.homeButtonCustomURL == "https://developer.apple.com")
        #expect(reloaded.defaultFontFamily == .pingFangTC)
        #expect(reloaded.mediaAutoplayPolicy == .blockAll)
        #expect(reloaded.pdfViewingMode == .download)
        #expect(reloaded.locationPermission == .block)
        #expect(reloaded.cameraPermission == .block)
        #expect(reloaded.microphonePermission == .ask)
        #expect(reloaded.notificationsPermission == .block)
        #expect(reloaded.clipboardPermission == .block)
        #expect(reloaded.defaultShieldLevel == .aggressive)
        #expect(reloaded.httpsUpgradeLevel == .strict)
        #expect(reloaded.cookieBlockingLevel == "封鎖全部")
        #expect(reloaded.fingerprintingBlockingLevel == .strict)
        #expect(reloaded.blockScriptsByDefault == true)
        #expect(reloaded.safeBrowsingLevel == .enhanced)
        #expect(reloaded.dnsOverHttpsProvider == .cloudflare)
        #expect(reloaded.selectedSearchEngine == .kagi)
        #expect(reloaded.selectedPrivateSearchEngine == .braveSearch)
        #expect(reloaded.interfaceDisplayLanguage == .jaJP)
        #expect(reloaded.preferredLanguages.first == "ja-JP")
        #expect(reloaded.offerPageTranslation == false)
        #expect(reloaded.highContrastEnabled == true)
        #expect(reloaded.liveCaptionsEnabled == true)
        #expect(reloaded.captionTextSize == .extraLarge)
        #expect(reloaded.minimumFontSizePt == 18)
        #expect(reloaded.continueRunningInBackground == true)
        #expect(reloaded.hardwareAccelerationEnabled == false)

        // Resetting defaults restores all browser preferences while preserving Keychain keys & saved passwords.
        reloaded.resetAllBrowserPreferencesToDefaults()
        #expect(reloaded.startupBehavior == .newTab)
        #expect(reloaded.defaultPageZoomPercent == 100)
        #expect(reloaded.fontSizePreset == .medium)
        #expect(reloaded.sidePanelDisplayBehavior == .always)
        #expect(reloaded.sidePanelPosition == .right)
        #expect(reloaded.pdfViewingMode == .openInBrowser)
        #expect(reloaded.httpsUpgradeLevel == .standard)
        #expect(reloaded.fingerprintingBlockingLevel == .standard)
        #expect(reloaded.safeBrowsingLevel == .standard)
        #expect(reloaded.dnsOverHttpsProvider == .osDefault)
        #expect(reloaded.selectedSearchEngine == .google)
        #expect(reloaded.selectedPrivateSearchEngine == .duckDuckGo)
        #expect(reloaded.interfaceDisplayLanguage == .zhTW)
        #expect(reloaded.highContrastEnabled == false)
        #expect(reloaded.liveCaptionsEnabled == false)
        #expect(reloaded.hardwareAccelerationEnabled == true)
        #expect(reloaded.continueRunningInBackground == false)

        #expect(try keychain.getSecret(for: .openRouterOAuthToken)?.exposeUTF8String() == "sk-or-keep-safe-after-reset")
        #expect(try keychain.getSecret(for: savedPwd.keychainIdentifier)?.exposeUTF8String() == "SecretPassword!")
    }

    @Test("Safari permission error stays hidden on initial scan and only appears (dismissible) after an explicit failed Safari import")
    func safariPermissionErrorIsSilentOnLoadAndDismissibleOnFailure() async throws {
        _ = NSApplication.shared
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-safari-banner-\(UUID().uuidString)", isDirectory: true)
        let dataDir = tempRoot.appendingPathComponent("core-data", isDirectory: true)
        let fakeHome = tempRoot.appendingPathComponent("fake-home", isDirectory: true)
        let safariDir = fakeHome.appendingPathComponent("Library/Safari", isDirectory: true)
        let safariBookmarksURL = safariDir.appendingPathComponent("Bookmarks.plist")

        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: Int16(0o600))],
                ofItemAtPath: safariBookmarksURL.path
            )
            try? FileManager.default.removeItem(at: tempRoot)
        }

        try FileManager.default.createDirectory(at: safariDir, withIntermediateDirectories: true)
        try Data("unreadable".utf8).write(to: safariBookmarksURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o000))],
            ofItemAtPath: safariBookmarksURL.path
        )

        let coordinator = BrowserMigrationCoordinator(dataDirectory: dataDir, homeDirectory: fakeHome)
        let vm = SettingsViewModel(
            coreService: PrismCoreService(dataDir: dataDir.path),
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            preferencesStore: nil,
            migrationCoordinator: coordinator
        )
        defer { vm.stopLocalMcpServer() }

        // Initial discovery must NEVER show a stuck warning banner before the user clicks Import Safari.
        vm.refreshMigrationProfiles()
        let safariProfile = try #require(vm.detectedBrowserProfiles.first { $0.browser == .safari })
        #expect(vm.activeSafariPermissionError == nil)

        // Only after explicitly attempting to import Safari does the dismissible error appear.
        let result = await vm.migrateProfile(safariProfile)
        #expect(result == nil)
        #expect(vm.activeSafariPermissionError?.contains("完整磁碟取用權限") == true)

        vm.dismissSafariPermissionError()
        vm.dismissMigrationError()
        #expect(vm.activeSafariPermissionError == nil)
        #expect(vm.migrationErrorMessage == nil)
    }

    @Test("Ora AI tab slot, Extensions/Profiles integration hooks, Touch ID gated password copy, and clean non-promotional copy")
    func oraAISlotExtensionsHooksAndPasswordCopyRequireTouchID() async throws {
        _ = NSApplication.shared
        let authEvaluator = StubHumanAuthEvaluator(outcome: .denied(reason: "Touch ID denied"))
        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let vm = SettingsViewModel(
            coreService: PrismCoreService(dataDir: ":memory:"),
            keychainStore: keychain,
            authGate: LocalAuthGate(evaluator: authEvaluator),
            preferencesStore: nil
        )
        defer { vm.stopLocalMcpServer() }

        // 1. Ora AI section routing & search
        #expect(SettingsTab.from(settingsURL: "prism://settings/ora-ai") == .oraAI)
        #expect(SettingsTab.oraAI.title == "Ora AI")
        vm.searchQuery = "Ora AI"
        #expect(vm.filteredSearchItems.contains { $0.section == .oraAI })
        vm.clearSearch()

        // 2. Integration hooks for Chrome Web Store & Multi-Profile management
        var openedStore = false
        var managedProfiles = false
        var createdProfile = false
        vm.onOpenChromeWebStore = { openedStore = true }
        vm.onManageProfiles = { managedProfiles = true }
        vm.onCreateProfile = { createdProfile = true }
        vm.openChromeWebStore()
        vm.openProfilesManagement()
        vm.triggerCreateProfile()
        #expect(openedStore == true)
        #expect(managedProfiles == true)
        #expect(createdProfile == true)

        // 3. SettingsWindowController accepts injectable Ora AI / Extensions / Profiles slots cleanly
        let controller = SettingsWindowController(
            viewModel: vm,
            oraAISettingsContent: { AnyView(Text("Injected Ora AI")) },
            extensionsSettingsContent: { AnyView(Text("Injected Extensions")) },
            profilesManagementContent: { AnyView(Text("Injected Profiles")) }
        )
        let window = try #require(controller.window)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(window.minSize == SettingsWindowController.minimumContentSize)

        // 4. Copying a saved password MUST enforce Touch ID / LocalAuthGate
        let meta = try #require(vm.saveWebsitePassword(origin: "https://github.com", username: "user", password: "TopSecretPassword"))
        let testPasteboard = NSPasteboard(name: NSPasteboard.Name("com.projectprism.test.pwd.\(UUID().uuidString)"))
        testPasteboard.clearContents()

        let deniedCopy = await vm.copyWebsitePassword(id: meta.id, pasteboard: testPasteboard)
        #expect(deniedCopy == false)
        #expect(testPasteboard.string(forType: .string) == nil)

        authEvaluator.setOutcome(.authenticated)
        let allowedCopy = await vm.copyWebsitePassword(id: meta.id, pasteboard: testPasteboard)
        #expect(allowedCopy == true)
        #expect(testPasteboard.string(forType: .string) == "TopSecretPassword")

        // 5. Verify no forbidden tokens or promotional AI fluff remain in settings metadata
        let forbiddenTokens = ["Rewards", "BAT", "Wallet", "錢包", "VPN", "News", "Sync", "Leo", "Tor", "Web3"]
        let aiFluffTokens = ["30 秒一鍵", "零明文落盤", "軍事級", "由 Rust 核心即時守護", "不透過 WKWebView"]
        let allMetadata =
            SettingsTab.allCases.flatMap { [$0.title, $0.subtitle] }
            + SettingsViewModel.allSearchItems.flatMap { [$0.title, $0.subtitle] }
            + ProviderKeyDescriptor.allProviders.flatMap { [$0.title, $0.subtitle] }

        for token in forbiddenTokens + aiFluffTokens {
            #expect(
                allMetadata.contains { $0.localizedCaseInsensitiveContains(token) } == false,
                "Unexpected token '\(token)' found in Settings metadata"
            )
        }
    }

    @Test("Toolbar AI Toolbox and Workflow Recorder visibility toggles persist, bi-directionally sync via broadcast, and reset to defaults")
    func toolbarAiToolboxAndWorkflowRecorderVisibilityPersistSyncAndReset() throws {
        _ = NSApplication.shared
        let suiteName = "com.projectprism.tests.toolbar-buttons.\(UUID().uuidString)"
        let prefs = try #require(UserDefaults(suiteName: suiteName))
        defer { prefs.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let store = BrowserPreferencesStore(userDefaults: prefs)
        let coreService = PrismCoreService(dataDir: ":memory:")
        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let authGate = LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated))

        // 1. Store defaults to visible (`true`) for both toolbar buttons.
        #expect(store.loadShowAiToolboxButton() == true)
        #expect(store.loadShowWorkflowRecorderButton() == true)

        var receivedEvents: [(aiToolbox: Bool?, workflowRecorder: Bool?)] = []
        let observer = center.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeToolbarButtonsVisibilityNotification,
            object: nil,
            queue: nil
        ) { note in
            let ai = note.userInfo?[BrowserPreferencesBroadcast.showAiToolboxButtonUserInfoKey] as? Bool
            let recorder = note.userInfo?[BrowserPreferencesBroadcast.showWorkflowRecorderButtonUserInfoKey] as? Bool
            MainActor.assumeIsolated {
                receivedEvents.append((ai, recorder))
            }
        }
        defer { center.removeObserver(observer) }

        let vm = SettingsViewModel(
            coreService: coreService,
            keychainStore: keychain,
            authGate: authGate,
            preferencesStore: prefs,
            notificationCenter: center
        )
        defer { vm.stopLocalMcpServer() }

        #expect(vm.showAiToolboxButton == true)
        #expect(vm.showWorkflowRecorderButton == true)

        // 2. Toggling from Settings persists to BrowserPreferencesStore and posts broadcast.
        vm.setShowAiToolboxButton(false)
        #expect(vm.showAiToolboxButton == false)
        #expect(store.loadShowAiToolboxButton() == false)
        #expect(store.loadShowWorkflowRecorderButton() == true)
        #expect(receivedEvents.count == 1)
        #expect(receivedEvents.last?.aiToolbox == false)
        #expect(receivedEvents.last?.workflowRecorder == true)

        vm.setShowWorkflowRecorderButton(false)
        #expect(vm.showWorkflowRecorderButton == false)
        #expect(store.loadShowWorkflowRecorderButton() == false)
        #expect(receivedEvents.count == 2)
        #expect(receivedEvents.last?.aiToolbox == false)
        #expect(receivedEvents.last?.workflowRecorder == false)

        // 3. Fresh ViewModel instance restores persisted values from BrowserPreferencesStore.
        let reloaded = SettingsViewModel(
            coreService: coreService,
            keychainStore: keychain,
            authGate: authGate,
            preferencesStore: prefs,
            notificationCenter: center
        )
        defer { reloaded.stopLocalMcpServer() }
        #expect(reloaded.showAiToolboxButton == false)
        #expect(reloaded.showWorkflowRecorderButton == false)

        // 4. Bi-directional sync: external toolbar context-menu broadcast immediately updates SettingsViewModel without echo loops.
        let countBeforeExternalBroadcast = receivedEvents.count
        store.saveShowAiToolboxButton(true)
        BrowserPreferencesBroadcast.postToolbarButtonsVisibilityChanged(
            showAiToolboxButton: true,
            showWorkflowRecorderButton: false,
            center: center
        )
        #expect(vm.showAiToolboxButton == true)
        #expect(vm.showWorkflowRecorderButton == false)
        #expect(reloaded.showAiToolboxButton == true)
        #expect(reloaded.showWorkflowRecorderButton == false)
        #expect(receivedEvents.count == countBeforeExternalBroadcast + 1)

        // Partial userInfo broadcast updates only the provided key.
        center.post(
            name: BrowserPreferencesBroadcast.didChangeToolbarButtonsVisibilityNotification,
            object: nil,
            userInfo: [BrowserPreferencesBroadcast.showWorkflowRecorderButtonUserInfoKey: true]
        )
        #expect(vm.showAiToolboxButton == true)
        #expect(vm.showWorkflowRecorderButton == true)

        // 5. Resetting browser preferences restores both keys to `true` and broadcasts the change.
        vm.setShowAiToolboxButton(false)
        vm.setShowWorkflowRecorderButton(false)
        let countBeforeReset = receivedEvents.count
        vm.resetAllBrowserPreferencesToDefaults()

        #expect(vm.showAiToolboxButton == true)
        #expect(vm.showWorkflowRecorderButton == true)
        #expect(reloaded.showAiToolboxButton == true)
        #expect(reloaded.showWorkflowRecorderButton == true)
        #expect(store.loadShowAiToolboxButton() == true)
        #expect(store.loadShowWorkflowRecorderButton() == true)
        #expect(prefs.object(forKey: BrowserPreferencesStore.Keys.showAiToolboxButton) == nil)
        #expect(prefs.object(forKey: BrowserPreferencesStore.Keys.showWorkflowRecorderButton) == nil)
        #expect(receivedEvents.count == countBeforeReset + 1)
        #expect(receivedEvents.last?.aiToolbox == true)
        #expect(receivedEvents.last?.workflowRecorder == true)
    }
}
