import CefBridge
import Foundation
import PrismAppCore
import PrismCoreService
import PrismSecurity
import Testing

@Suite("Settings Applier: Language, Download & Autofill Coordination Tests")
@MainActor
struct SettingsLangDownloadAutofillTests {

    // MARK: - Helpers

    private func makeIsolatedUserDefaults(tag: String) -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "com.projectprism.tests.set07.\(tag).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    private func makeTempDirectory(tag: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-set07-\(tag)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeExtensionRecord(
        id: String,
        name: String,
        isEnabled: Bool,
        isUnpacked: Bool = false
    ) -> ChromeExtensionRecord {
        ChromeExtensionRecord(
            id: id,
            name: name,
            version: "2026.1.0",
            description: "Test extension",
            installPath: "/tmp/prism-ext-\(id)",
            manifestVersion: 3,
            isEnabled: isEnabled,
            isUnpacked: isUnpacked
        )
    }

    // MARK: - 1. Language Synchronization & Four-Locale Accept-Language CSV

    @Test("Four supported interface languages produce normalized Accept-Language CSV headers")
    func fourLocaleAcceptLanguageNormalization() {
        // Traditional Chinese (zh-TW)
        let zhTW = LanguageDownloadAutofillApplier.buildNormalizedAcceptLanguageCSV(
            interfaceLanguage: .zhTW,
            preferredLanguages: ["zh-TW", "en-US"]
        )
        #expect(zhTW == "zh-TW,zh;q=0.9,en-US;q=0.8")

        // Simplified Chinese (zh-CN)
        let zhCN = LanguageDownloadAutofillApplier.buildNormalizedAcceptLanguageCSV(
            interfaceLanguage: .zhCN,
            preferredLanguages: ["zh-CN", "en-US"]
        )
        #expect(zhCN == "zh-CN,zh;q=0.9,en-US;q=0.8")

        // English (en-US)
        let enUS = LanguageDownloadAutofillApplier.buildNormalizedAcceptLanguageCSV(
            interfaceLanguage: .enUS,
            preferredLanguages: ["en-US"]
        )
        #expect(enUS == "en-US,en;q=0.9")

        // Japanese (ja-JP)
        let jaJP = LanguageDownloadAutofillApplier.buildNormalizedAcceptLanguageCSV(
            interfaceLanguage: .jaJP,
            preferredLanguages: ["ja-JP", "en-US"]
        )
        #expect(jaJP == "ja-JP,ja;q=0.9,en-US;q=0.8")
    }

    @Test("Accept-Language CSV normalizes casing, deduplicates, strips injection payloads, and floors q-weight at 0.1")
    func acceptLanguageSanitizationAndWeightFloor() {
        let noisy = LanguageDownloadAutofillApplier.buildNormalizedAcceptLanguageCSV(
            interfaceLanguage: .zhTW,
            preferredLanguages: [
                "  zh_tw ",
                "zh-hant;q=0.5",
                "en_us",
                "EN-US",
                "bad\r\nX-Injected: 1",
                "ja_jp",
                "ko",
                "fr",
                "de",
                "es",
                "it",
                "pt-br",
                "nl",
                "sv",
                "pl",
            ]
        )

        #expect(noisy.hasPrefix("zh-TW,zh;q=0.9,zh-Hant;q=0.8,en-US;q=0.7,ja-JP;q=0.6"))
        #expect(!noisy.contains("X-Injected"))
        #expect(!noisy.contains("\r"))
        #expect(!noisy.contains("\n"))
        // Must never emit q=0.0 (which means "not acceptable" in RFC 9110).
        #expect(!noisy.contains(";q=0.0"))
        #expect(noisy.hasSuffix("pl;q=0.1"))
    }

    @Test("Language notification synchronizes BrowserLocalization and invokes CEF intl.accept_languages callback")
    func languageNotificationSynchronizesLocalizationAndCefCallback() {
        let (defaults, suiteName) = makeIsolatedUserDefaults(tag: "lang-sync")
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let store = BrowserPreferencesStore(userDefaults: defaults)
        let localization = BrowserLocalization(userDefaults: defaults, notificationCenter: center)
        let downloadManager = DownloadManager(userDefaults: defaults)

        var receivedAcceptLanguages: [String] = []
        var receivedSpellChecks: [Bool] = []
        var receivedTranslateOffers: [Bool] = []

        let applier = LanguageDownloadAutofillApplier(
            preferencesStore: store,
            localization: localization,
            downloadManager: downloadManager,
            notificationCenter: center,
            installedExtensionsProvider: { [] },
            onApplyAcceptLanguages: { csv in receivedAcceptLanguages.append(csv) },
            onApplySpellCheckEnabled: { enabled in receivedSpellChecks.append(enabled) },
            onApplyOfferPageTranslation: { enabled in receivedTranslateOffers.append(enabled) }
        )

        BrowserPreferencesBroadcast.postLanguagesChanged(
            preferredLanguages: ["ja-JP", "en-US"],
            spellCheckEnabled: false,
            interfaceDisplayLanguage: .jaJP,
            offerPageTranslation: false,
            center: center
        )

        #expect(localization.currentLanguage == .japanese)
        #expect(localization.currentLanguageCode == "ja-JP")
        #expect(applier.currentLanguageSnapshot.interfaceDisplayLanguage == .jaJP)
        #expect(applier.currentLanguageSnapshot.acceptLanguageCSV == "ja-JP,ja;q=0.9,en-US;q=0.8")
        #expect(receivedAcceptLanguages == ["ja-JP,ja;q=0.9,en-US;q=0.8"])
        #expect(receivedSpellChecks == [false])
        #expect(receivedTranslateOffers == [false])

        // Switch to Simplified Chinese and verify live update.
        BrowserPreferencesBroadcast.postLanguagesChanged(
            preferredLanguages: ["zh-CN", "en-US"],
            spellCheckEnabled: true,
            interfaceDisplayLanguage: .zhCN,
            offerPageTranslation: true,
            center: center
        )

        #expect(localization.currentLanguage == .zhHans)
        #expect(localization.currentLanguageCode == "zh-CN")
        #expect(receivedAcceptLanguages.last == "zh-CN,zh;q=0.9,en-US;q=0.8")
        #expect(receivedSpellChecks.last == true)
        #expect(receivedTranslateOffers.last == true)
    }

    // MARK: - 2. Download Directory Validation, Symlink Escape Guard & Live Update

    @Test("Download path validation accepts valid writable directories and rejects empty, relative, control-char, and non-directory paths")
    func downloadPathValidationBaselineCases() throws {
        let tempRoot = try makeTempDirectory(tag: "dl-valid")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fallbackDir = tempRoot.appendingPathComponent("FallbackDownloads", isDirectory: true)
        let customDir = tempRoot.appendingPathComponent("CustomDownloads", isDirectory: true)
        try FileManager.default.createDirectory(at: fallbackDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: customDir, withIntermediateDirectories: true)

        let regularFile = tempRoot.appendingPathComponent("not-a-dir.txt")
        try Data("hello".utf8).write(to: regularFile)

        let canonicalFallback = fallbackDir.standardizedFileURL.resolvingSymlinksInPath().path
        let canonicalCustom = customDir.standardizedFileURL.resolvingSymlinksInPath().path
        let allowedRoots = [tempRoot.path]

        // 1. Valid existing writable directory.
        let okResult = LanguageDownloadAutofillApplier.validateAndSanitizeDownloadDirectoryPath(
            customDir.path,
            fallbackDirectoryPath: fallbackDir.path,
            allowedRootDirectories: allowedRoots
        )
        #expect(okResult.resolvedPath == canonicalCustom)
        #expect(okResult.didFallbackToDefault == false)
        #expect(okResult.rejectionReason == nil)

        // 2. Empty / whitespace path falls back to default Downloads.
        let emptyResult = LanguageDownloadAutofillApplier.validateAndSanitizeDownloadDirectoryPath(
            "   \n\t ",
            fallbackDirectoryPath: fallbackDir.path,
            allowedRootDirectories: allowedRoots
        )
        #expect(emptyResult.resolvedPath == canonicalFallback)
        #expect(emptyResult.didFallbackToDefault == true)
        #expect(emptyResult.rejectionReason == .emptyPath)

        // 3. Relative path falls back.
        let relativeResult = LanguageDownloadAutofillApplier.validateAndSanitizeDownloadDirectoryPath(
            "Downloads/Subfolder",
            fallbackDirectoryPath: fallbackDir.path,
            allowedRootDirectories: allowedRoots
        )
        #expect(relativeResult.resolvedPath == canonicalFallback)
        #expect(relativeResult.didFallbackToDefault == true)
        #expect(relativeResult.rejectionReason == .relativePath)

        // 4. Control character / NUL injection falls back.
        let controlResult = LanguageDownloadAutofillApplier.validateAndSanitizeDownloadDirectoryPath(
            customDir.path + "\u{0000}/evil",
            fallbackDirectoryPath: fallbackDir.path,
            allowedRootDirectories: allowedRoots
        )
        #expect(controlResult.resolvedPath == canonicalFallback)
        #expect(controlResult.didFallbackToDefault == true)
        #expect(controlResult.rejectionReason == .controlCharacter)

        // 5. Regular file path (not a directory) falls back.
        let fileResult = LanguageDownloadAutofillApplier.validateAndSanitizeDownloadDirectoryPath(
            regularFile.path,
            fallbackDirectoryPath: fallbackDir.path,
            allowedRootDirectories: allowedRoots
        )
        #expect(fileResult.resolvedPath == canonicalFallback)
        #expect(fileResult.didFallbackToDefault == true)
        #expect(fileResult.rejectionReason == .notADirectory)

        // 6. Protected system directory falls back.
        let systemResult = LanguageDownloadAutofillApplier.validateAndSanitizeDownloadDirectoryPath(
            "/etc",
            fallbackDirectoryPath: fallbackDir.path,
            allowedRootDirectories: allowedRoots
        )
        #expect(systemResult.resolvedPath == canonicalFallback)
        #expect(systemResult.didFallbackToDefault == true)
        #expect(systemResult.rejectionReason == .restrictedSystemDirectory)

        // 7. Non-existent subfolder inside a valid writable ancestor is accepted.
        let futureSubfolder = customDir.appendingPathComponent("NewDownloadsSubfolder", isDirectory: true)
        let futureResult = LanguageDownloadAutofillApplier.validateAndSanitizeDownloadDirectoryPath(
            futureSubfolder.path,
            fallbackDirectoryPath: fallbackDir.path,
            allowedRootDirectories: allowedRoots
        )
        #expect(futureResult.resolvedPath == canonicalCustom + "/NewDownloadsSubfolder")
        #expect(futureResult.didFallbackToDefault == false)
        #expect(futureResult.rejectionReason == nil)

        // 8. Unwritable directory falls back safely.
        let readOnlyDir = tempRoot.appendingPathComponent("ReadOnlyDownloads", isDirectory: true)
        try FileManager.default.createDirectory(at: readOnlyDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnlyDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnlyDir.path)
        }
        if !FileManager.default.isWritableFile(atPath: readOnlyDir.path) {
            let unwritableResult = LanguageDownloadAutofillApplier.validateAndSanitizeDownloadDirectoryPath(
                readOnlyDir.path,
                fallbackDirectoryPath: fallbackDir.path,
                allowedRootDirectories: allowedRoots
            )
            #expect(unwritableResult.resolvedPath == canonicalFallback)
            #expect(unwritableResult.didFallbackToDefault == true)
            #expect(unwritableResult.rejectionReason == .notWritable)
        }
    }

    @Test("Download path validation blocks symlink escapes, ancestor symlinks, and dangling symlinks")
    func downloadPathValidationBlocksSymlinkEscapes() throws {
        let sandboxRoot = try makeTempDirectory(tag: "dl-symlink-sandbox")
        let outsideRoot = try makeTempDirectory(tag: "dl-symlink-outside")
        defer {
            try? FileManager.default.removeItem(at: sandboxRoot)
            try? FileManager.default.removeItem(at: outsideRoot)
        }

        let fallbackDir = sandboxRoot.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: fallbackDir, withIntermediateDirectories: true)
        let canonicalFallback = fallbackDir.standardizedFileURL.resolvingSymlinksInPath().path
        let allowedRoots = [sandboxRoot.path]

        // 1. Direct symlink pointing outside the allowed sandbox root.
        let escapeLink = sandboxRoot.appendingPathComponent("escape-link")
        try FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: outsideRoot)

        let directEscape = LanguageDownloadAutofillApplier.validateAndSanitizeDownloadDirectoryPath(
            escapeLink.path,
            fallbackDirectoryPath: fallbackDir.path,
            allowedRootDirectories: allowedRoots
        )
        #expect(directEscape.resolvedPath == canonicalFallback)
        #expect(directEscape.didFallbackToDefault == true)
        #expect(directEscape.rejectionReason == .symlinkEscape)

        // 2. Nested child path beneath a symlinked parent directory.
        let nestedUnderSymlink = escapeLink.appendingPathComponent("nested-child")
        let ancestorEscape = LanguageDownloadAutofillApplier.validateAndSanitizeDownloadDirectoryPath(
            nestedUnderSymlink.path,
            fallbackDirectoryPath: fallbackDir.path,
            allowedRootDirectories: allowedRoots
        )
        #expect(ancestorEscape.resolvedPath == canonicalFallback)
        #expect(ancestorEscape.didFallbackToDefault == true)
        #expect(ancestorEscape.rejectionReason == .symlinkEscape)

        // 3. Symlink targeting /etc.
        let etcLink = sandboxRoot.appendingPathComponent("etc-link")
        try FileManager.default.createSymbolicLink(
            at: etcLink,
            withDestinationURL: URL(fileURLWithPath: "/etc")
        )
        let etcEscape = LanguageDownloadAutofillApplier.validateAndSanitizeDownloadDirectoryPath(
            etcLink.path,
            fallbackDirectoryPath: fallbackDir.path,
            allowedRootDirectories: allowedRoots
        )
        #expect(etcEscape.resolvedPath == canonicalFallback)
        #expect(etcEscape.didFallbackToDefault == true)
        #expect(etcEscape.rejectionReason == .symlinkEscape)

        // 4. Dangling symlink.
        let danglingLink = sandboxRoot.appendingPathComponent("dangling-link")
        try FileManager.default.createSymbolicLink(
            atPath: danglingLink.path,
            withDestinationPath: "/nonexistent/prism-target-\(UUID().uuidString)"
        )
        let danglingResult = LanguageDownloadAutofillApplier.validateAndSanitizeDownloadDirectoryPath(
            danglingLink.path,
            fallbackDirectoryPath: fallbackDir.path,
            allowedRootDirectories: allowedRoots
        )
        #expect(danglingResult.resolvedPath == canonicalFallback)
        #expect(danglingResult.didFallbackToDefault == true)
        #expect(danglingResult.rejectionReason == .symlinkEscape)
    }

    @Test("Download preferences notification immediately updates DownloadManager with sanitized directory and ask-before-save")
    func downloadPreferencesNotificationUpdatesDownloadManager() throws {
        let (defaults, suiteName) = makeIsolatedUserDefaults(tag: "dl-live")
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempRoot = try makeTempDirectory(tag: "dl-live-root")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fallbackDir = tempRoot.appendingPathComponent("DefaultDownloads", isDirectory: true)
        let customDir = tempRoot.appendingPathComponent("ProjectsDownloads", isDirectory: true)
        try FileManager.default.createDirectory(at: fallbackDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: customDir, withIntermediateDirectories: true)

        let canonicalFallback = fallbackDir.standardizedFileURL.resolvingSymlinksInPath().path
        let canonicalCustom = customDir.standardizedFileURL.resolvingSymlinksInPath().path

        let center = NotificationCenter()
        let store = BrowserPreferencesStore(userDefaults: defaults)
        let localization = BrowserLocalization(userDefaults: defaults, notificationCenter: center)
        let downloadManager = DownloadManager(userDefaults: defaults)

        var appliedSnapshots: [DownloadPreferenceSnapshot] = []
        let applier = LanguageDownloadAutofillApplier(
            preferencesStore: store,
            localization: localization,
            downloadManager: downloadManager,
            notificationCenter: center,
            defaultDownloadsDirectoryPath: fallbackDir.path,
            allowedDownloadRoots: [tempRoot.path],
            installedExtensionsProvider: { [] },
            onApplyDownloadPreferences: { snapshot in appliedSnapshots.append(snapshot) }
        )

        // Valid custom directory + askWhereToSaveBeforeDownload = true.
        BrowserPreferencesBroadcast.postDownloadPreferencesChanged(
            directoryPath: customDir.path,
            askWhereToSaveBeforeDownload: true,
            center: center
        )

        #expect(downloadManager.downloadDirectoryPath == canonicalCustom)
        #expect(downloadManager.askWhereToSaveBeforeDownload == true)
        #expect(applier.currentDownloadSnapshot.didFallbackToDefault == false)
        #expect(appliedSnapshots.count == 1)

        // Empty path must fall back to default Downloads while keeping askWhereToSaveBeforeDownload updated.
        BrowserPreferencesBroadcast.postDownloadPreferencesChanged(
            directoryPath: "   ",
            askWhereToSaveBeforeDownload: false,
            center: center
        )

        #expect(downloadManager.downloadDirectoryPath == canonicalFallback)
        #expect(downloadManager.askWhereToSaveBeforeDownload == false)
        #expect(applier.currentDownloadSnapshot.didFallbackToDefault == true)
        #expect(applier.currentDownloadSnapshot.rejectionReason == .emptyPath)
        #expect(appliedSnapshots.count == 2)
    }

    // MARK: - 3. Autofill & Third-Party Password Manager Extension Coordination

    @Test("resolveEffectiveAutofillPreferences transfers full password, address, and payment autofill control to Bitwarden by default and restores native toggles on opt-out")
    func resolveEffectiveAutofillPreferencesTruthTable() {
        // Case A: No password manager extension — all user toggles pass through faithfully.
        let noExtAllOn = LanguageDownloadAutofillApplier.resolveEffectiveAutofillPreferences(
            userOfferToSavePasswords: true,
            userAutofillAddresses: true,
            userAutofillPayments: true,
            hasActivePasswordManagerExtension: false
        )
        #expect(noExtAllOn == CefAutofillPreferences(
            credentialsEnableService: true,
            credentialsEnableAutosignin: true,
            autofillProfileEnabled: true,
            autofillCreditCardEnabled: true
        ))
        #expect(noExtAllOn.coreAutofillBoolPreferences == [
            "credentials_enable_service": true,
            "credentials_enable_autosignin": true,
            "autofill.profile_enabled": true,
            "autofill.credit_card_enabled": true,
        ])
        #expect(noExtAllOn.boolPreferences == [
            "credentials_enable_service": true,
            "credentials_enable_autosignin": true,
            "autofill.profile_enabled": true,
            "autofill.credit_card_enabled": true,
            "autofill.credit_card_cvc_storage_enabled": true,
            "autofill.payment_methods_mandatory_reauth": false,
            "payments.can_make_payment_enabled": true,
        ])

        // Case B: No password manager extension, user disables passwords & payments manually.
        let noExtCustom = LanguageDownloadAutofillApplier.resolveEffectiveAutofillPreferences(
            userOfferToSavePasswords: false,
            userAutofillAddresses: true,
            userAutofillPayments: false,
            hasActivePasswordManagerExtension: false
        )
        #expect(noExtCustom == CefAutofillPreferences(
            credentialsEnableService: false,
            credentialsEnableAutosignin: false,
            autofillProfileEnabled: true,
            autofillCreditCardEnabled: false
        ))

        // Case C: Bitwarden / password manager extension active in default `.extensionPreferred` mode —
        // ALL four Chromium native autofill services (passwords, auto-sign-in, contact addresses,
        // and payment methods) MUST be suppressed to `false` so Bitwarden acts as the default browser
        // autofill & password manager without competing Chromium popups (matching Brave).
        let withPasswordManager = LanguageDownloadAutofillApplier.resolveEffectiveAutofillPreferences(
            userOfferToSavePasswords: true,
            userAutofillAddresses: true,
            userAutofillPayments: true,
            hasActivePasswordManagerExtension: true
        )
        #expect(withPasswordManager == CefAutofillPreferences(
            credentialsEnableService: false,
            credentialsEnableAutosignin: false,
            autofillProfileEnabled: false,
            autofillCreditCardEnabled: false
        ))

        // Case C2: User clicks "停用" on the extension-controlled banner (`.browserBuiltIn` mode) —
        // native user toggles immediately take effect again even while Bitwarden stays installed/enabled.
        let userOptedOutOfExtensionControl = LanguageDownloadAutofillApplier.resolveEffectiveAutofillPreferences(
            userOfferToSavePasswords: true,
            userAutoSignInEnabled: true,
            userAutofillAddresses: true,
            userAutofillPayments: false,
            hasActivePasswordManagerExtension: true,
            defaultProviderMode: .browserBuiltIn
        )
        #expect(userOptedOutOfExtensionControl == CefAutofillPreferences(
            credentialsEnableService: true,
            credentialsEnableAutosignin: true,
            autofillProfileEnabled: true,
            autofillCreditCardEnabled: false
        ))

        // Case D: Explicit autoSignIn disabled when no password manager extension is active.
        let explicitAutoSignInOff = LanguageDownloadAutofillApplier.resolveEffectiveAutofillPreferences(
            userOfferToSavePasswords: true,
            userAutoSignInEnabled: false,
            userAutofillAddresses: false,
            userAutofillPayments: true,
            hasActivePasswordManagerExtension: false
        )
        #expect(explicitAutoSignInOff == CefAutofillPreferences(
            credentialsEnableService: true,
            credentialsEnableAutosignin: false,
            autofillProfileEnabled: false,
            autofillCreditCardEnabled: true
        ))

        // Case E: Incognito autofill policy — disabled by default (blocks autofill + canMakePayment in private windows),
        // mirrors standard prefs only when user explicitly enables "在無痕式視窗中允許自動填入".
        #expect(noExtAllOn.incognitoBoolPreferences == [
            "credentials_enable_service": false,
            "credentials_enable_autosignin": false,
            "autofill.profile_enabled": false,
            "autofill.credit_card_enabled": false,
            "autofill.credit_card_cvc_storage_enabled": false,
            "autofill.payment_methods_mandatory_reauth": false,
            "payments.can_make_payment_enabled": false,
        ])
        let incognitoAllowed = LanguageDownloadAutofillApplier.resolveEffectiveAutofillPreferences(
            userOfferToSavePasswords: true,
            userAutoSignInEnabled: true,
            userAutofillAddresses: true,
            userAutofillPayments: true,
            hasActivePasswordManagerExtension: false,
            savePaymentSecurityCodes: false,
            requireAuthBeforePaymentAutofill: true,
            allowSitesToCheckPaymentMethods: false,
            allowAutofillInIncognito: true
        )
        #expect(incognitoAllowed.incognitoBoolPreferences == incognitoAllowed.boolPreferences)
        #expect(incognitoAllowed.boolPreferences["autofill.credit_card_cvc_storage_enabled"] == false)
        #expect(incognitoAllowed.boolPreferences["autofill.payment_methods_mandatory_reauth"] == true)
        #expect(incognitoAllowed.boolPreferences["payments.can_make_payment_enabled"] == false)
    }

    @Test("Enabling and disabling Bitwarden or 1Password dynamically hands over full autofill control while preserving user Settings toggles")
    func passwordManagerExtensionDynamicCoordination() {
        let (defaults, suiteName) = makeIsolatedUserDefaults(tag: "autofill-ext")
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let store = BrowserPreferencesStore(userDefaults: defaults)
        store.saveBool(true, forKey: BrowserPreferencesStore.Keys.offerToSavePasswords)
        store.saveBool(true, forKey: BrowserPreferencesStore.Keys.autoSignInEnabled)
        store.saveBool(true, forKey: LanguageDownloadAutofillApplier.autofillAddressesEnabledDefaultsKey)
        store.saveBool(true, forKey: BrowserPreferencesStore.Keys.paymentAutofillEnabled)

        let localization = BrowserLocalization(userDefaults: defaults, notificationCenter: center)
        let downloadManager = DownloadManager(userDefaults: defaults)

        var installedExtensions: [ChromeExtensionRecord] = []
        var dispatchedPrefs: [CefAutofillPreferences] = []

        let applier = LanguageDownloadAutofillApplier(
            preferencesStore: store,
            localization: localization,
            downloadManager: downloadManager,
            notificationCenter: center,
            installedExtensionsProvider: { installedExtensions },
            onApplyCefAutofillPreferences: { prefs in dispatchedPrefs.append(prefs) },
            applyImmediately: true
        )

        // Initially no password manager extension -> all Chromium native autofill services enabled.
        #expect(applier.isPasswordManagerExtensionActive == false)
        #expect(applier.isExtensionControllingAutofill == false)
        #expect(applier.defaultProviderMode == .extensionPreferred)
        #expect(applier.currentAutofillPreferences.credentialsEnableService == true)
        #expect(applier.currentAutofillPreferences.credentialsEnableAutosignin == true)
        #expect(applier.currentAutofillPreferences.autofillProfileEnabled == true)
        #expect(applier.currentAutofillPreferences.autofillCreditCardEnabled == true)

        // Install and enable Bitwarden (official Chrome Web Store ID) alongside 1Password ->
        // Bitwarden MUST be prioritized as the primary default manager and replace ALL 4 native autofill services.
        installedExtensions = [
            makeExtensionRecord(
                id: "aeblfdkhhhdcdjpifhhbdiojplfjncoa",
                name: "1Password – Password Manager",
                isEnabled: true
            ),
            makeExtensionRecord(
                id: "nngceckbapebfimnlniiiahkandclblb",
                name: "Bitwarden Password Manager",
                isEnabled: true
            ),
        ]
        center.post(name: .prismExtensionsDidChange, object: nil)

        #expect(applier.isPasswordManagerExtensionActive == true)
        #expect(applier.isExtensionControllingAutofill == true)
        #expect(applier.primaryDefaultAutofillExtension?.id == "nngceckbapebfimnlniiiahkandclblb")
        #expect(applier.currentAutofillPreferences.credentialsEnableService == false)
        #expect(applier.currentAutofillPreferences.credentialsEnableAutosignin == false)
        #expect(applier.currentAutofillPreferences.autofillProfileEnabled == false)
        #expect(applier.currentAutofillPreferences.autofillCreditCardEnabled == false)
        // Crucial invariant: user's native Settings toggles in UserDefaults are NEVER overwritten!
        #expect(store.loadBool(forKey: BrowserPreferencesStore.Keys.offerToSavePasswords, default: false) == true)
        #expect(store.loadBool(forKey: LanguageDownloadAutofillApplier.autofillAddressesEnabledDefaultsKey, default: false) == true)
        #expect(store.loadBool(forKey: BrowserPreferencesStore.Keys.paymentAutofillEnabled, default: false) == true)

        // User switches provider mode to `.browserBuiltIn` (clicking "停用" on the Bitwarden banner) ->
        // all 4 native toggles immediately take effect again while Bitwarden stays installed.
        store.saveDefaultAutofillProviderMode(.browserBuiltIn)
        BrowserPreferencesBroadcast.postAutofillPreferencesChanged(
            offerToSavePasswords: true,
            autoSignInEnabled: true,
            autofillAddressesEnabled: true,
            paymentAutofillEnabled: true,
            defaultAutofillProviderMode: .browserBuiltIn,
            center: center
        )
        #expect(applier.isPasswordManagerExtensionActive == true)
        #expect(applier.isExtensionControllingAutofill == false)
        #expect(applier.currentAutofillPreferences.credentialsEnableService == true)
        #expect(applier.currentAutofillPreferences.autofillProfileEnabled == true)
        #expect(applier.currentAutofillPreferences.autofillCreditCardEnabled == true)

        // Switch back to `.extensionPreferred` -> Bitwarden immediately resumes full default control.
        store.saveDefaultAutofillProviderMode(.extensionPreferred)
        BrowserPreferencesBroadcast.postAutofillPreferencesChanged(
            offerToSavePasswords: true,
            autoSignInEnabled: true,
            autofillAddressesEnabled: true,
            paymentAutofillEnabled: true,
            defaultAutofillProviderMode: .extensionPreferred,
            center: center
        )
        #expect(applier.isExtensionControllingAutofill == true)
        #expect(applier.currentAutofillPreferences.credentialsEnableService == false)
        #expect(applier.currentAutofillPreferences.autofillProfileEnabled == false)
        #expect(applier.currentAutofillPreferences.autofillCreditCardEnabled == false)

        // Disable all password manager extensions -> user's preserved native toggles immediately resume effect!
        installedExtensions[0].isEnabled = false
        installedExtensions[1].isEnabled = false
        center.post(name: .prismExtensionsDidChange, object: nil)

        #expect(applier.isPasswordManagerExtensionActive == false)
        #expect(applier.isExtensionControllingAutofill == false)
        #expect(applier.activePasswordManagerExtensionNames.isEmpty)
        #expect(applier.currentAutofillPreferences.credentialsEnableService == true)
        #expect(applier.currentAutofillPreferences.credentialsEnableAutosignin == true)
        #expect(applier.currentAutofillPreferences.autofillProfileEnabled == true)
        #expect(applier.currentAutofillPreferences.autofillCreditCardEnabled == true)

        // Enable unpacked 1Password build -> detected by name keyword and suppresses native autofill.
        installedExtensions = [
            makeExtensionRecord(
                id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                name: "1Password – Password Manager (Dev)",
                isEnabled: true,
                isUnpacked: true
            ),
        ]
        center.post(name: .prismExtensionsDidChange, object: nil)

        #expect(applier.isPasswordManagerExtensionActive == true)
        #expect(applier.isExtensionControllingAutofill == true)
        #expect(applier.currentAutofillPreferences.credentialsEnableService == false)
        #expect(applier.currentAutofillPreferences.autofillProfileEnabled == false)
        #expect(applier.currentAutofillPreferences.autofillCreditCardEnabled == false)
        #expect(dispatchedPrefs.count >= 6)
    }

    @Test("Autofill broadcast updates effective CEF preferences and respects manual toggle changes")
    func autofillBroadcastUpdatesPreferences() {
        let (defaults, suiteName) = makeIsolatedUserDefaults(tag: "autofill-broadcast")
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let store = BrowserPreferencesStore(userDefaults: defaults)
        let localization = BrowserLocalization(userDefaults: defaults, notificationCenter: center)
        let downloadManager = DownloadManager(userDefaults: defaults)

        var lastApplied: CefAutofillPreferences?
        let applier = LanguageDownloadAutofillApplier(
            preferencesStore: store,
            localization: localization,
            downloadManager: downloadManager,
            notificationCenter: center,
            installedExtensionsProvider: { [] },
            onApplyCefAutofillPreferences: { prefs in lastApplied = prefs }
        )

        BrowserPreferencesBroadcast.postAutofillPreferencesChanged(
            offerToSavePasswords: false,
            autoSignInEnabled: false,
            autofillAddressesEnabled: true,
            paymentAutofillEnabled: false,
            center: center
        )

        #expect(applier.currentAutofillPreferences == CefAutofillPreferences(
            credentialsEnableService: false,
            credentialsEnableAutosignin: false,
            autofillProfileEnabled: true,
            autofillCreditCardEnabled: false
        ))
        #expect(lastApplied == applier.currentAutofillPreferences)

        // Direct UserDefaults mutation (delivered via NotificationCenter.default) must also sync.
        store.saveBool(true, forKey: BrowserPreferencesStore.Keys.offerToSavePasswords)
        store.saveBool(true, forKey: BrowserPreferencesStore.Keys.autoSignInEnabled)
        store.saveBool(true, forKey: BrowserPreferencesStore.Keys.paymentAutofillEnabled)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: defaults)

        #expect(applier.currentAutofillPreferences == CefAutofillPreferences(
            credentialsEnableService: true,
            credentialsEnableAutosignin: true,
            autofillProfileEnabled: true,
            autofillCreditCardEnabled: true
        ))
        #expect(lastApplied == applier.currentAutofillPreferences)
    }

    // MARK: - 4. RAII Observer Lifecycle (Zero Leaks)

    @Test("Deallocating LanguageDownloadAutofillApplier removes all NotificationCenter observers cleanly")
    func raiiObserverBoxPreventsLeaksAfterDeinit() {
        let (defaults, suiteName) = makeIsolatedUserDefaults(tag: "raii-deinit")
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let store = BrowserPreferencesStore(userDefaults: defaults)
        let localization = BrowserLocalization(userDefaults: defaults, notificationCenter: center)
        let downloadManager = DownloadManager(userDefaults: defaults)

        var callbackCount = 0
        var applier: LanguageDownloadAutofillApplier? = LanguageDownloadAutofillApplier(
            preferencesStore: store,
            localization: localization,
            downloadManager: downloadManager,
            notificationCenter: center,
            installedExtensionsProvider: { [] },
            onApplyAcceptLanguages: { _ in callbackCount += 1 },
            onApplyDownloadPreferences: { _ in callbackCount += 1 },
            onApplyCefAutofillPreferences: { _ in callbackCount += 1 }
        )

        BrowserPreferencesBroadcast.postLanguagesChanged(
            preferredLanguages: ["en-US"],
            spellCheckEnabled: true,
            interfaceDisplayLanguage: .enUS,
            center: center
        )
        #expect(callbackCount == 1)

        // Release applier; RAII observer box must unregister every token across both custom and default centers.
        applier = nil
        _ = applier

        BrowserPreferencesBroadcast.postLanguagesChanged(
            preferredLanguages: ["zh-TW"],
            spellCheckEnabled: true,
            interfaceDisplayLanguage: .zhTW,
            center: center
        )
        BrowserPreferencesBroadcast.postDownloadPreferencesChanged(
            directoryPath: DownloadManager.defaultDownloadsDirectoryPath,
            askWhereToSaveBeforeDownload: true,
            center: center
        )
        BrowserPreferencesBroadcast.postAutofillPreferencesChanged(
            offerToSavePasswords: false,
            paymentAutofillEnabled: false,
            center: center
        )
        center.post(name: .prismExtensionsDidChange, object: nil)
        store.saveBool(false, forKey: BrowserPreferencesStore.Keys.offerToSavePasswords)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: defaults)

        #expect(callbackCount == 1)
    }

    // MARK: - 5. Brave Autofill Subpages, Bitwarden Takeover, Keychain Payments & CEF Incognito Prefs

    @Test("CEF pref allowlist accepts new payment/CVC/reauth keys and incognito pref bridge enforces allowlist")
    func cefBridgeAutofillPrefWhitelistAndIncognitoBridge() {
        let newPaymentKeys = [
            "autofill.credit_card_cvc_storage_enabled",
            "autofill.payment_methods_mandatory_reauth",
            "payments.can_make_payment_enabled",
        ]
        for key in newPaymentKeys {
            let allowed = key.withCString { prism_cef_runtime_is_allowed_pref_key($0) }
            #expect(allowed == true)
            let setStd = key.withCString { prism_cef_runtime_set_pref_bool($0, true) }
            #expect(setStd == true)
            let setIncognito = key.withCString { prism_cef_runtime_set_incognito_pref_bool($0, false) }
            #expect(setIncognito == true)
        }

        // Non-whitelisted and nil keys MUST be rejected on the incognito pref bridge as well.
        #expect(prism_cef_runtime_set_incognito_pref_bool(nil, false) == false)
        #expect("extensions.settings".withCString { prism_cef_runtime_set_incognito_pref_bool($0, false) } == false)
        #expect("download.default_directory".withCString { prism_cef_runtime_set_incognito_pref_bool($0, true) } == false)
    }

    @Test("SettingsViewModel exposes Bitwarden takeover controls, Manage navigation, Disable opt-out, and re-enable")
    func settingsViewModelBitwardenTakeoverDisableAndManageFlow() throws {
        let (defaults, suiteName) = makeIsolatedUserDefaults(tag: "vm-bitwarden")
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = try makeTempDirectory(tag: "vm-bitwarden")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let extStorage = tempDir.appendingPathComponent("ext-storage", isDirectory: true)
        let extSource = tempDir.appendingPathComponent("bitwarden-unpacked", isDirectory: true)
        try FileManager.default.createDirectory(at: extSource, withIntermediateDirectories: true)

        let manifestJSON = """
        {
          "manifest_version": 3,
          "name": "Bitwarden Password Manager",
          "version": "2026.2.0",
          "description": "A secure and free password manager for all of your devices.",
          "permissions": ["privacy", "storage", "tabs"]
        }
        """
        try Data(manifestJSON.utf8).write(to: extSource.appendingPathComponent("manifest.json"))

        let extManager = ChromeExtensionManager(storageDirectoryURL: extStorage)
        let bitwardenRecord = try extManager.loadUnpacked(from: extSource)
        #expect(bitwardenRecord.isEnabled == true)

        let center = NotificationCenter()
        let coreService = PrismCoreService(dataDir: tempDir.path)
        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let authGate = LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated))

        let vm = SettingsViewModel(
            coreService: coreService,
            keychainStore: keychain,
            authGate: authGate,
            preferencesStore: defaults,
            notificationCenter: center,
            chromeExtensionManager: extManager
        )
        defer { vm.stopLocalMcpServer() }

        // 1. By default, Bitwarden automatically takes over browser autofill & password management.
        #expect(vm.defaultAutofillProviderMode == .extensionPreferred)
        #expect(vm.activeDefaultAutofillExtension?.id == bitwardenRecord.id)
        #expect(vm.isAutofillControlledByExtension == true)
        #expect(vm.controllingAutofillExtensionName == "Bitwarden 密碼管理工具")

        // 2. Clicking "管理 ↗" navigates to Settings -> Extensions with Bitwarden focused.
        vm.openControllingExtensionManagement()
        #expect(vm.selectedTab == .extensions)
        #expect(vm.focusedExtensionID == bitwardenRecord.id)

        // 3. Clicking "停用" releases browser autofill control back to built-in toggles without uninstalling Bitwarden.
        vm.disableExtensionAutofillControl()
        #expect(vm.defaultAutofillProviderMode == .browserBuiltIn)
        #expect(vm.isAutofillControlledByExtension == false)
        #expect(vm.installedBitwardenExtension?.isEnabled == true)

        // 4. Even if Bitwarden was disabled in Extensions, calling `enableExtensionAutofillControl()`
        // re-enables Bitwarden and restores it as the default browser autofill & password manager.
        vm.setChromeExtensionEnabled(false, id: bitwardenRecord.id)
        #expect(vm.activeDefaultAutofillExtension == nil)
        vm.enableExtensionAutofillControl()
        #expect(vm.defaultAutofillProviderMode == .extensionPreferred)
        #expect(vm.installedBitwardenExtension?.isEnabled == true)
        #expect(vm.isAutofillControlledByExtension == true)
    }

    @Test("Payment methods store PAN and CVC strictly in Keychain, require Touch ID to reveal, and respect CVC storage toggle")
    func paymentMethodsKeychainOnlyAndTouchIdGate() async throws {
        let (defaults, suiteName) = makeIsolatedUserDefaults(tag: "vm-payments")
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = try makeTempDirectory(tag: "vm-payments")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let center = NotificationCenter()
        let coreService = PrismCoreService(dataDir: tempDir.path)
        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let approvedGate = LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated))

        let vm = SettingsViewModel(
            coreService: coreService,
            keychainStore: keychain,
            authGate: approvedGate,
            preferencesStore: defaults,
            notificationCenter: center,
            chromeExtensionManager: ChromeExtensionManager(
                storageDirectoryURL: tempDir.appendingPathComponent("ext", isDirectory: true)
            )
        )
        defer { vm.stopLocalMcpServer() }

        // 1. Reject invalid card numbers, expiry months, and CVC lengths cleanly.
        #expect(vm.savePaymentMethod(cardholderName: "Alice", cardNumber: "1234", expiryMonth: 12, expiryYear: 2029) == nil)
        #expect(vm.savePaymentMethod(cardholderName: "Alice", cardNumber: "4111111111111111", expiryMonth: 13, expiryYear: 2029) == nil)
        #expect(vm.savePaymentMethod(cardholderName: "Alice", cardNumber: "4111111111111111", expiryMonth: 8, expiryYear: 2029, securityCode: "12") == nil)

        // 2. Save a valid Visa card with CVC -> metadata stores only brand/last4, secrets strictly in Keychain.
        let secretPan = "4111222233334444"
        let secretCvc = "847"
        let saved = try #require(
            vm.savePaymentMethod(
                cardholderName: "Alex Chen",
                cardNumber: "4111 2222 3333 4444",
                expiryMonth: 9,
                expiryYear: 2029,
                nickname: "Corporate Visa",
                securityCode: secretCvc
            )
        )
        #expect(saved.brand == "Visa")
        #expect(saved.last4 == "4444")
        #expect(saved.hasCvcStored == true)
        #expect(vm.savedPaymentMethodMetadata.count == 1)

        // Zero plaintext PAN or CVC in UserDefaults.
        let defaultsDump = String(describing: defaults.dictionaryRepresentation())
        #expect(defaultsDump.contains(secretPan) == false)
        #expect(defaultsDump.contains(secretCvc) == false)

        // Keychain holds both card number and CVC secrets.
        #expect(try keychain.getSecret(for: saved.keychainIdentifier)?.exposeUTF8String() == secretPan)
        #expect(try keychain.getSecret(for: saved.cvcKeychainIdentifier)?.exposeUTF8String() == secretCvc)

        // 3. Denied Touch ID MUST NOT reveal the card number.
        let deniedVM = SettingsViewModel(
            coreService: coreService,
            keychainStore: keychain,
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .denied(reason: "Touch ID cancelled"))),
            preferencesStore: defaults,
            notificationCenter: center,
            chromeExtensionManager: ChromeExtensionManager(
                storageDirectoryURL: tempDir.appendingPathComponent("ext2", isDirectory: true)
            )
        )
        defer { deniedVM.stopLocalMcpServer() }
        #expect(await deniedVM.revealPaymentMethodCardNumber(id: saved.id) == nil)
        #expect(deniedVM.revealedCardNumberByID[saved.id] == nil)

        // 4. Approved Touch ID reveals exact card number; hideAll clears in-memory state; delete purges Keychain + metadata.
        let revealed = await vm.revealPaymentMethodCardNumber(id: saved.id)
        #expect(revealed == secretPan)
        #expect(vm.revealedCardNumberByID[saved.id] == secretPan)
        vm.hideAllRevealedPaymentCards()
        #expect(vm.revealedCardNumberByID.isEmpty == true)

        #expect(vm.deletePaymentMethod(id: saved.id) == true)
        #expect(vm.savedPaymentMethodMetadata.isEmpty == true)
        #expect(try keychain.getSecret(for: saved.keychainIdentifier) == nil)
        #expect(try keychain.getSecret(for: saved.cvcKeychainIdentifier) == nil)

        // 5. When `savePaymentSecurityCodes == false`, CVC is never persisted to Keychain.
        vm.setSavePaymentSecurityCodes(false)
        let savedNoCvc = try #require(
            vm.savePaymentMethod(
                cardholderName: "Alex Chen",
                cardNumber: "5500000000000004",
                expiryMonth: 5,
                expiryYear: 2030,
                securityCode: "999"
            )
        )
        #expect(savedNoCvc.brand == "Mastercard")
        #expect(savedNoCvc.hasCvcStored == false)
        #expect(try keychain.getSecret(for: savedNoCvc.cvcKeychainIdentifier) == nil)
    }

    @Test("Brave Autofill subpage URLs route accurately across SettingsTab, SettingsViewModel, AddressBarInputResolver, and BrowserWindowController")
    func braveAutofillSubpageRoutingAndWindowTitleResolution() throws {
        // 1. URL slug -> SettingsTab, AutofillSubpage, and tab display title.
        let routes: [(url: String, subpage: AutofillSubpage, expectedTitle: String)] = [
            ("prism://settings/autofill", .overview, "設定 - 自動填入和密碼"),
            ("prism://settings/passwords", .passwords, "設定 - 密碼管理工具"),
            ("prism://settings/payments", .payments, "設定 - 付款方式"),
            ("prism://settings/contactInfo", .contactInfo, "設定 - 聯絡資訊"),
            ("prism://settings/addresses", .contactInfo, "設定 - 聯絡資訊"),
        ]
        for route in routes {
            #expect(SettingsTab.from(settingsURL: route.url) == .autofill)
            #expect(SettingsViewModel.autofillSubpage(fromSettingsURL: route.url) == route.subpage)
            #expect(AddressBarInputResolver.displayTitle(for: route.url) == route.expectedTitle)
        }

        // 2. BrowserWindowController opens and switches directly into Payments / Contact Info / Passwords subpages.
        let (defaults, suiteName) = makeIsolatedUserDefaults(tag: "vm-routes")
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = try makeTempDirectory(tag: "vm-routes")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let center = NotificationCenter()
        let coreService = PrismCoreService(dataDir: tempDir.path)
        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let authGate = LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated))
        let settingsVM = SettingsViewModel(
            coreService: coreService,
            keychainStore: keychain,
            authGate: authGate,
            preferencesStore: defaults,
            notificationCenter: center,
            chromeExtensionManager: ChromeExtensionManager(
                storageDirectoryURL: tempDir.appendingPathComponent("ext", isDirectory: true)
            )
        )
        defer { settingsVM.stopLocalMcpServer() }

        let controller = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://example.com",
            notificationCenter: center,
            preferencesStore: defaults,
            bookmarkHistoryStore: BookmarkHistoryStore(dataDirectory: tempDir),
            keychainStore: keychain,
            authGate: authGate,
            settingsViewModel: settingsVM,
            downloadManager: DownloadManager(userDefaults: defaults)
        )
        defer { controller.performCleanupOnClose() }

        _ = controller.openSettingsInTab(selecting: .autofill, autofillSubpage: .payments)
        #expect(settingsVM.selectedTab == .autofill)
        #expect(settingsVM.autofillSubpage == .payments)
        #expect(controller.tabManager.activeTab?.url == "prism://settings/payments")

        _ = controller.openSettingsInTab(selecting: .autofill, autofillSubpage: .contactInfo)
        #expect(settingsVM.autofillSubpage == .contactInfo)
        #expect(controller.tabManager.activeTab?.url == "prism://settings/contactInfo")

        _ = controller.openSettingsInTab(selecting: .autofill, autofillSubpage: .passwords)
        #expect(settingsVM.autofillSubpage == .passwords)
        #expect(controller.tabManager.activeTab?.url == "prism://settings/passwords")
    }
}
