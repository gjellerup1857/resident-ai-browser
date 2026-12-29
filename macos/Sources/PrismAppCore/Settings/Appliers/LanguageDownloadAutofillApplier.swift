import Combine
import Darwin
import Foundation

// MARK: - Autofill Preferences Broadcast Extension

public extension BrowserPreferencesBroadcast {
    /// Posted whenever autofill & password settings change in Settings -> 自動填入和密碼.
    static let didChangeAutofillPreferencesNotification = Notification.Name(
        "com.projectprism.browser.autofillPreferencesDidChange"
    )

    static let offerToSavePasswordsUserInfoKey = "offerToSavePasswords"
    static let autoSignInEnabledUserInfoKey = "autoSignInEnabled"
    static let autofillAddressesEnabledUserInfoKey = "autofillAddressesEnabled"
    static let paymentAutofillEnabledUserInfoKey = "paymentAutofillEnabled"
    static let defaultAutofillProviderModeUserInfoKey = "defaultAutofillProviderMode"
    static let requireAuthBeforePaymentAutofillUserInfoKey = "requireAuthBeforePaymentAutofill"
    static let savePaymentSecurityCodesUserInfoKey = "savePaymentSecurityCodes"
    static let allowSitesToCheckPaymentMethodsUserInfoKey = "allowSitesToCheckPaymentMethods"
    static let allowAutofillInIncognitoUserInfoKey = "allowAutofillInIncognito"

    /// Broadcasts updated autofill preferences across windows and live CEF appliers.
    static func postAutofillPreferencesChanged(
        offerToSavePasswords: Bool,
        autoSignInEnabled: Bool = true,
        autofillAddressesEnabled: Bool = true,
        paymentAutofillEnabled: Bool,
        defaultAutofillProviderMode: AutofillDefaultProviderMode? = nil,
        requireAuthBeforePaymentAutofill: Bool? = nil,
        savePaymentSecurityCodes: Bool? = nil,
        allowSitesToCheckPaymentMethods: Bool? = nil,
        allowAutofillInIncognito: Bool? = nil,
        center: NotificationCenter = .default
    ) {
        var userInfo: [String: Any] = [
            offerToSavePasswordsUserInfoKey: offerToSavePasswords,
            autoSignInEnabledUserInfoKey: autoSignInEnabled,
            autofillAddressesEnabledUserInfoKey: autofillAddressesEnabled,
            paymentAutofillEnabledUserInfoKey: paymentAutofillEnabled,
        ]
        if let defaultAutofillProviderMode {
            userInfo[defaultAutofillProviderModeUserInfoKey] = defaultAutofillProviderMode.rawValue
        }
        if let requireAuthBeforePaymentAutofill {
            userInfo[requireAuthBeforePaymentAutofillUserInfoKey] = requireAuthBeforePaymentAutofill
        }
        if let savePaymentSecurityCodes {
            userInfo[savePaymentSecurityCodesUserInfoKey] = savePaymentSecurityCodes
        }
        if let allowSitesToCheckPaymentMethods {
            userInfo[allowSitesToCheckPaymentMethodsUserInfoKey] = allowSitesToCheckPaymentMethods
        }
        if let allowAutofillInIncognito {
            userInfo[allowAutofillInIncognitoUserInfoKey] = allowAutofillInIncognito
        }
        center.post(
            name: didChangeAutofillPreferencesNotification,
            object: nil,
            userInfo: userInfo
        )
    }
}

// MARK: - CEF Autofill Preferences Model

/// Effective Chromium / CEF autofill and password manager preference batch.
///
/// When a third-party password manager extension (such as Bitwarden or 1Password) is active and
/// `defaultProviderMode == .extensionPreferred` (the default), ALL four competing Chromium native
/// autofill services (`credentials_enable_service`, `credentials_enable_autosignin`,
/// `autofill.profile_enabled`, and `autofill.credit_card_enabled`) are automatically set to `false`
/// so the extension cleanly replaces the browser's native autofill & password manager end-to-end
/// (matching Brave's "Controlled by Bitwarden Password Manager" model), while preserving the
/// user's own toggle values in Settings so disabling the extension restores native behavior cleanly.
public struct CefAutofillPreferences: Sendable, Equatable, Codable {
    /// Canonical Chromium / CEF preference keys.
    public enum PreferenceKey {
        public static let credentialsEnableService = "credentials_enable_service"
        public static let credentialsEnableAutosignin = "credentials_enable_autosignin"
        public static let autofillProfileEnabled = "autofill.profile_enabled"
        public static let autofillCreditCardEnabled = "autofill.credit_card_enabled"
        public static let autofillCreditCardCvcStorageEnabled = "autofill.credit_card_cvc_storage_enabled"
        public static let autofillPaymentMethodsMandatoryReauth = "autofill.payment_methods_mandatory_reauth"
        public static let paymentsCanMakePaymentEnabled = "payments.can_make_payment_enabled"
        public static let intlAcceptLanguages = "intl.accept_languages"
    }

    /// Maps to Chromium `credentials_enable_service`.
    public let credentialsEnableService: Bool
    /// Maps to Chromium `credentials_enable_autosignin`.
    public let credentialsEnableAutosignin: Bool
    /// Maps to Chromium `autofill.profile_enabled`.
    public let autofillProfileEnabled: Bool
    /// Maps to Chromium `autofill.credit_card_enabled`.
    public let autofillCreditCardEnabled: Bool
    /// Maps to Chromium `autofill.credit_card_cvc_storage_enabled`.
    public let savePaymentSecurityCodes: Bool
    /// Maps to Chromium `autofill.payment_methods_mandatory_reauth`.
    public let requireAuthBeforePaymentAutofill: Bool
    /// Maps to Chromium `payments.can_make_payment_enabled`.
    public let allowSitesToCheckPaymentMethods: Bool
    /// Whether incognito windows may use autofill preferences.
    public let allowAutofillInIncognito: Bool

    public init(
        credentialsEnableService: Bool,
        credentialsEnableAutosignin: Bool,
        autofillProfileEnabled: Bool,
        autofillCreditCardEnabled: Bool,
        savePaymentSecurityCodes: Bool = true,
        requireAuthBeforePaymentAutofill: Bool = false,
        allowSitesToCheckPaymentMethods: Bool = true,
        allowAutofillInIncognito: Bool = false
    ) {
        self.credentialsEnableService = credentialsEnableService
        self.credentialsEnableAutosignin = credentialsEnableAutosignin
        self.autofillProfileEnabled = autofillProfileEnabled
        self.autofillCreditCardEnabled = autofillCreditCardEnabled
        self.savePaymentSecurityCodes = savePaymentSecurityCodes
        self.requireAuthBeforePaymentAutofill = requireAuthBeforePaymentAutofill
        self.allowSitesToCheckPaymentMethods = allowSitesToCheckPaymentMethods
        self.allowAutofillInIncognito = allowAutofillInIncognito
    }

    /// Core 4 Chromium autofill boolean prefs (preserving compatibility with existing call sites).
    public var coreAutofillBoolPreferences: [String: Bool] {
        [
            PreferenceKey.credentialsEnableService: credentialsEnableService,
            PreferenceKey.credentialsEnableAutosignin: credentialsEnableAutosignin,
            PreferenceKey.autofillProfileEnabled: autofillProfileEnabled,
            PreferenceKey.autofillCreditCardEnabled: autofillCreditCardEnabled,
        ]
    }

    /// Full dictionary keyed by canonical Chromium / CEF preference path for standard profile dispatch.
    public var boolPreferences: [String: Bool] {
        [
            PreferenceKey.credentialsEnableService: credentialsEnableService,
            PreferenceKey.credentialsEnableAutosignin: credentialsEnableAutosignin,
            PreferenceKey.autofillProfileEnabled: autofillProfileEnabled,
            PreferenceKey.autofillCreditCardEnabled: autofillCreditCardEnabled,
            PreferenceKey.autofillCreditCardCvcStorageEnabled: savePaymentSecurityCodes,
            PreferenceKey.autofillPaymentMethodsMandatoryReauth: requireAuthBeforePaymentAutofill,
            PreferenceKey.paymentsCanMakePaymentEnabled: allowSitesToCheckPaymentMethods,
        ]
    }

    /// Effective boolean prefs for Incognito `CefRequestContext`: when `allowAutofillInIncognito` is
    /// `false`, forces all native Chromium autofill & `canMakePayment` probes off in private windows.
    public var incognitoBoolPreferences: [String: Bool] {
        guard allowAutofillInIncognito else {
            return [
                PreferenceKey.credentialsEnableService: false,
                PreferenceKey.credentialsEnableAutosignin: false,
                PreferenceKey.autofillProfileEnabled: false,
                PreferenceKey.autofillCreditCardEnabled: false,
                PreferenceKey.autofillCreditCardCvcStorageEnabled: false,
                PreferenceKey.autofillPaymentMethodsMandatoryReauth: false,
                PreferenceKey.paymentsCanMakePaymentEnabled: false,
            ]
        }
        return boolPreferences
    }
}

// MARK: - Language & Download Snapshots

/// Immutable snapshot of synchronized language preferences and normalized `Accept-Language` CSV.
public struct LanguagePreferenceSnapshot: Sendable, Equatable {
    public let interfaceDisplayLanguage: InterfaceDisplayLanguage
    public let preferredLanguages: [String]
    /// Normalized RFC 9110 `Accept-Language` CSV with q-weights (e.g. `zh-TW,zh;q=0.9,en-US;q=0.8`).
    public let acceptLanguageCSV: String
    public let spellCheckEnabled: Bool
    public let offerPageTranslation: Bool

    public init(
        interfaceDisplayLanguage: InterfaceDisplayLanguage,
        preferredLanguages: [String],
        acceptLanguageCSV: String,
        spellCheckEnabled: Bool,
        offerPageTranslation: Bool
    ) {
        self.interfaceDisplayLanguage = interfaceDisplayLanguage
        self.preferredLanguages = preferredLanguages
        self.acceptLanguageCSV = acceptLanguageCSV
        self.spellCheckEnabled = spellCheckEnabled
        self.offerPageTranslation = offerPageTranslation
    }
}

/// Reason why a candidate download directory path was rejected and fell back to `~/Downloads`.
public enum DownloadPathRejectionReason: String, Sendable, Equatable, Codable {
    case emptyPath
    case controlCharacter
    case relativePath
    case symlinkEscape
    case restrictedSystemDirectory
    case notADirectory
    case notWritable
}

/// Validation outcome for a sanitized download directory path.
public struct DownloadPathValidationResult: Sendable, Equatable {
    public let resolvedPath: String
    public let didFallbackToDefault: Bool
    public let rejectionReason: DownloadPathRejectionReason?

    public init(
        resolvedPath: String,
        didFallbackToDefault: Bool,
        rejectionReason: DownloadPathRejectionReason?
    ) {
        self.resolvedPath = resolvedPath
        self.didFallbackToDefault = didFallbackToDefault
        self.rejectionReason = rejectionReason
    }
}

/// Immutable snapshot of applied download preferences.
public struct DownloadPreferenceSnapshot: Sendable, Equatable {
    public let downloadDirectoryPath: String
    public let askWhereToSaveBeforeDownload: Bool
    public let didFallbackToDefault: Bool
    public let rejectionReason: DownloadPathRejectionReason?

    public init(
        downloadDirectoryPath: String,
        askWhereToSaveBeforeDownload: Bool,
        didFallbackToDefault: Bool,
        rejectionReason: DownloadPathRejectionReason?
    ) {
        self.downloadDirectoryPath = downloadDirectoryPath
        self.askWhereToSaveBeforeDownload = askWhereToSaveBeforeDownload
        self.didFallbackToDefault = didFallbackToDefault
        self.rejectionReason = rejectionReason
    }
}

// MARK: - RAII Notification Observer Box (Swift 6 Strict Concurrency Safe)

/// Non-isolated RAII container that automatically removes all registered `NotificationCenter`
/// observer tokens on `deinit` without touching `@MainActor` state (zero observer leaks).
private final class LanguageDownloadAutofillObserverBox: @unchecked Sendable {
    private struct Registration {
        let center: NotificationCenter
        let token: NSObjectProtocol
    }

    private let lock = NSLock()
    private let defaultCenter: NotificationCenter
    private var registrations: [Registration] = []

    init(center: NotificationCenter) {
        self.defaultCenter = center
    }

    func add(_ token: NSObjectProtocol, on center: NotificationCenter? = nil) {
        let targetCenter = center ?? defaultCenter
        lock.lock()
        registrations.append(Registration(center: targetCenter, token: token))
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        let current = registrations
        registrations.removeAll()
        lock.unlock()
        for entry in current {
            entry.center.removeObserver(entry.token)
        }
    }

    deinit {
        removeAll()
    }
}

// MARK: - Language, Download & Autofill Runtime Applier

/// Coordinates live runtime application of Language, Download, and Autofill settings across:
/// - `BrowserLocalization` (UI locale synchronization) and CEF `intl.accept_languages`;
/// - `DownloadManager` (sanitized download directory with symlink-escape protection + ask-before-save);
/// - CEF Autofill & Password preferences with automatic third-party password manager extension
///   coordination (Bitwarden, 1Password, Proton Pass, Dashlane, KeePassXC, etc.).
@MainActor
public final class LanguageDownloadAutofillApplier: ObservableObject {
    /// Optional `UserDefaults` key for an explicit address autofill toggle when present.
    public static let autofillAddressesEnabledDefaultsKey =
        "com.projectprism.browser.autofill.addressesEnabled"

    /// Official Chrome Web Store IDs for Bitwarden (preferred primary default manager when installed).
    public nonisolated static let bitwardenExtensionIDs: Set<String> = [
        "nngceckbapebfimnlniiiahkandclblb", // Bitwarden Password Manager
        "hccnnhgbibccigepcmlgppchkpfdophk", // Bitwarden Password Manager (Beta)
    ]

    /// Canonical Chrome Web Store URL for one-click Bitwarden installation when not yet installed.
    public nonisolated static let bitwardenWebStoreURL =
        "https://chromewebstore.google.com/detail/bitwarden-password-manage/nngceckbapebfimnlniiiahkandclblb"

    /// Official Chrome Web Store 32-character extension IDs for known password managers.
    public nonisolated static let knownPasswordManagerExtensionIDs: Set<String> = [
        "nngceckbapebfimnlniiiahkandclblb", // Bitwarden Password Manager
        "hccnnhgbibccigepcmlgppchkpfdophk", // Bitwarden Password Manager (Beta)
        "aeblfdkhhhdcdjpifhhbdiojplfjncoa", // 1Password – Password Manager
        "gejiddohjgogedgjnonbofjigllpkmbf", // 1Password Nightly
        "khgocmkkpikpnmmkgmdnfckapcdkgfaf", // 1Password Beta
        "ghmbeldphafepmbegfdlkpapadhbakde", // Proton Pass
        "fdjamakpfbbddfjaooikfcpapjohcfmg", // Dashlane
        "oboonakemofpalcgghocfoadofidjkkk", // KeePassXC-Browser
        "bfogiafebfohielmmehodmfbbebbbpei", // Keeper Password Manager
        "fooolghllnmhmmndgjiamiiodkpenpbb", // NordPass
        "hdokiejnpimakedhajhdlcegeplioahd", // LastPass
        "pnlccmojcmeohlpggmfnbbiapkmbliob", // RoboForm
        "kmcfomidfpdkfieipokbalgegidffkal", // Enpass
        "pejdijmoenmkgeppbflobdenhhabjlaj", // iCloud Passwords
    ]

    /// Name fragments used to identify unpacked / developer builds of password manager extensions.
    private nonisolated static let passwordManagerNameKeywords: [String] = [
        "bitwarden",
        "1password",
        "proton pass",
        "dashlane",
        "keepassxc",
        "nordpass",
        "lastpass",
        "roboform",
        "enpass",
        "keeper password",
        "icloud passwords",
        "password manager",
        "密碼管理",
    ]

    /// System paths that must never be accepted as browser download directories.
    private nonisolated static let restrictedSystemPathPrefixes: [String] = [
        "/System",
        "/etc",
        "/private/etc",
        "/usr",
        "/bin",
        "/sbin",
        "/dev",
        "/Library",
        "/Applications",
        "/private/var/root",
        "/private/var/db",
    ]

    @Published public private(set) var currentLanguageSnapshot: LanguagePreferenceSnapshot
    @Published public private(set) var currentDownloadSnapshot: DownloadPreferenceSnapshot
    @Published public private(set) var currentAutofillPreferences: CefAutofillPreferences
    @Published public private(set) var isPasswordManagerExtensionActive: Bool
    @Published public private(set) var isExtensionControllingAutofill: Bool
    @Published public private(set) var defaultProviderMode: AutofillDefaultProviderMode
    @Published public private(set) var activePasswordManagerExtensionNames: [String]
    @Published public private(set) var primaryDefaultAutofillExtension: ChromeExtensionRecord?

    /// Invoked with the normalized `Accept-Language` CSV to apply to CEF `intl.accept_languages`.
    public var onApplyAcceptLanguages: ((_ acceptLanguageCSV: String) -> Void)?
    /// Invoked when spell-check preference changes.
    public var onApplySpellCheckEnabled: ((_ enabled: Bool) -> Void)?
    /// Invoked when page translation offer preference changes.
    public var onApplyOfferPageTranslation: ((_ enabled: Bool) -> Void)?
    /// Invoked whenever validated download preferences are applied.
    public var onApplyDownloadPreferences: ((_ snapshot: DownloadPreferenceSnapshot) -> Void)?
    /// Invoked whenever effective Chromium / CEF autofill preferences are computed or updated.
    public var onApplyCefAutofillPreferences: ((_ preferences: CefAutofillPreferences) -> Void)?

    private let preferencesStore: BrowserPreferencesStore
    private let localization: BrowserLocalization
    private let downloadManager: DownloadManager
    private let notificationCenter: NotificationCenter
    private let observerBox: LanguageDownloadAutofillObserverBox
    private let defaultDownloadsDirectoryPath: String
    private let allowedDownloadRoots: [String]
    private let installedExtensionsProvider: @MainActor () -> [ChromeExtensionRecord]

    private struct ObservedUserAutofillToggles: Equatable {
        let offerToSavePasswords: Bool
        let autoSignInEnabled: Bool
        let autofillAddressesEnabled: Bool
        let paymentAutofillEnabled: Bool
        let defaultProviderMode: AutofillDefaultProviderMode
        let requireAuthBeforePaymentAutofill: Bool
        let savePaymentSecurityCodes: Bool
        let allowSitesToCheckPaymentMethods: Bool
        let allowAutofillInIncognito: Bool
    }

    private var lastObservedUserAutofillToggles: ObservedUserAutofillToggles

    public init(
        preferencesStore: BrowserPreferencesStore = .shared,
        localization: BrowserLocalization = .shared,
        downloadManager: DownloadManager = .shared,
        notificationCenter: NotificationCenter = .default,
        defaultDownloadsDirectoryPath: String = BrowserPreferencesStore.defaultDownloadDirectoryPath,
        allowedDownloadRoots: [String]? = nil,
        installedExtensionsProvider: (@MainActor () -> [ChromeExtensionRecord])? = nil,
        onApplyAcceptLanguages: ((_ acceptLanguageCSV: String) -> Void)? = nil,
        onApplySpellCheckEnabled: ((_ enabled: Bool) -> Void)? = nil,
        onApplyOfferPageTranslation: ((_ enabled: Bool) -> Void)? = nil,
        onApplyDownloadPreferences: ((_ snapshot: DownloadPreferenceSnapshot) -> Void)? = nil,
        onApplyCefAutofillPreferences: ((_ preferences: CefAutofillPreferences) -> Void)? = nil,
        applyImmediately: Bool = false
    ) {
        self.preferencesStore = preferencesStore
        self.localization = localization
        self.downloadManager = downloadManager
        self.notificationCenter = notificationCenter
        self.observerBox = LanguageDownloadAutofillObserverBox(center: notificationCenter)
        self.defaultDownloadsDirectoryPath = Self.canonicalFallbackDirectoryPath(defaultDownloadsDirectoryPath)
        self.allowedDownloadRoots = allowedDownloadRoots ?? Self.defaultAllowedDownloadRoots(
            defaultDownloadsDirectoryPath: defaultDownloadsDirectoryPath
        )
        self.installedExtensionsProvider = installedExtensionsProvider ?? {
            ChromeExtensionManager.shared.extensions
        }
        self.onApplyAcceptLanguages = onApplyAcceptLanguages
        self.onApplySpellCheckEnabled = onApplySpellCheckEnabled
        self.onApplyOfferPageTranslation = onApplyOfferPageTranslation
        self.onApplyDownloadPreferences = onApplyDownloadPreferences
        self.onApplyCefAutofillPreferences = onApplyCefAutofillPreferences

        // Compute initial language snapshot.
        let initialInterfaceLang = preferencesStore.loadInterfaceDisplayLanguage()
        let initialPreferred = preferencesStore.loadPreferredLanguages()
        let initialCSV = Self.buildNormalizedAcceptLanguageCSV(
            interfaceLanguage: initialInterfaceLang,
            preferredLanguages: initialPreferred
        )
        let initialSpellCheck = preferencesStore.loadBool(
            forKey: BrowserPreferencesStore.Keys.spellCheckEnabled,
            default: true
        )
        let initialOfferTranslate = preferencesStore.loadBool(
            forKey: BrowserPreferencesStore.Keys.offerPageTranslation,
            default: true
        )
        self.currentLanguageSnapshot = LanguagePreferenceSnapshot(
            interfaceDisplayLanguage: initialInterfaceLang,
            preferredLanguages: initialPreferred,
            acceptLanguageCSV: initialCSV,
            spellCheckEnabled: initialSpellCheck,
            offerPageTranslation: initialOfferTranslate
        )

        // Compute initial download snapshot.
        let initialRawDownloadDir = preferencesStore.loadDownloadDirectoryPath()
        let initialValidation = Self.validateAndSanitizeDownloadDirectoryPath(
            initialRawDownloadDir,
            fallbackDirectoryPath: self.defaultDownloadsDirectoryPath,
            allowedRootDirectories: self.allowedDownloadRoots
        )
        let initialAskBeforeSave = preferencesStore.loadBool(
            forKey: BrowserPreferencesStore.Keys.askWhereToSaveBeforeDownload,
            default: false
        )
        self.currentDownloadSnapshot = DownloadPreferenceSnapshot(
            downloadDirectoryPath: initialValidation.resolvedPath,
            askWhereToSaveBeforeDownload: initialAskBeforeSave,
            didFallbackToDefault: initialValidation.didFallbackToDefault,
            rejectionReason: initialValidation.rejectionReason
        )

        // Compute initial autofill preferences coordinated with active password manager extensions.
        let initialToggles = Self.readUserAutofillToggles(from: preferencesStore)
        self.lastObservedUserAutofillToggles = initialToggles

        let initialActivePasswordManagers = Self.activePasswordManagerExtensions(
            in: self.installedExtensionsProvider()
        )
        let hasActivePasswordManager = !initialActivePasswordManagers.isEmpty
        let primaryManager = Self.preferredDefaultPasswordManagerExtension(in: initialActivePasswordManagers)
        let extensionControls = hasActivePasswordManager && initialToggles.defaultProviderMode == .extensionPreferred
        self.isPasswordManagerExtensionActive = hasActivePasswordManager
        self.isExtensionControllingAutofill = extensionControls
        self.defaultProviderMode = initialToggles.defaultProviderMode
        self.activePasswordManagerExtensionNames = initialActivePasswordManagers.map(\.name)
        self.primaryDefaultAutofillExtension = primaryManager
        self.currentAutofillPreferences = Self.resolveEffectiveAutofillPreferences(
            userOfferToSavePasswords: initialToggles.offerToSavePasswords,
            userAutoSignInEnabled: initialToggles.autoSignInEnabled,
            userAutofillAddresses: initialToggles.autofillAddressesEnabled,
            userAutofillPayments: initialToggles.paymentAutofillEnabled,
            hasActivePasswordManagerExtension: hasActivePasswordManager,
            defaultProviderMode: initialToggles.defaultProviderMode,
            savePaymentSecurityCodes: initialToggles.savePaymentSecurityCodes,
            requireAuthBeforePaymentAutofill: initialToggles.requireAuthBeforePaymentAutofill,
            allowSitesToCheckPaymentMethods: initialToggles.allowSitesToCheckPaymentMethods,
            allowAutofillInIncognito: initialToggles.allowAutofillInIncognito
        )

        registerObservers()

        if applyImmediately {
            applyAllFromPreferences()
        }
    }

    /// Proactively removes all `NotificationCenter` observers before deallocation.
    public func stop() {
        observerBox.removeAll()
    }

    // MARK: - Unified Initial / Manual Synchronization

    /// Reads the latest language, download, and autofill preferences from `BrowserPreferencesStore`
    /// and dispatches all synchronized values to `BrowserLocalization`, `DownloadManager`, and CEF hooks.
    public func applyAllFromPreferences() {
        let interfaceLang = preferencesStore.loadInterfaceDisplayLanguage()
        let preferred = preferencesStore.loadPreferredLanguages()
        let spellCheck = preferencesStore.loadBool(
            forKey: BrowserPreferencesStore.Keys.spellCheckEnabled,
            default: true
        )
        let offerTranslate = preferencesStore.loadBool(
            forKey: BrowserPreferencesStore.Keys.offerPageTranslation,
            default: true
        )
        applyLanguagePreferences(
            interfaceLanguage: interfaceLang,
            preferredLanguages: preferred,
            spellCheckEnabled: spellCheck,
            offerPageTranslation: offerTranslate
        )

        let rawDownloadDir = preferencesStore.loadDownloadDirectoryPath()
        let askBeforeSave = preferencesStore.loadBool(
            forKey: BrowserPreferencesStore.Keys.askWhereToSaveBeforeDownload,
            default: false
        )
        applyDownloadPreferences(
            directoryPath: rawDownloadDir,
            askWhereToSaveBeforeDownload: askBeforeSave
        )

        refreshAutofillPreferences()
    }

    // MARK: - 1. Language Synchronization & Normalized Accept-Language CSV

    /// Builds a normalized RFC 9110 `Accept-Language` CSV header suitable for CEF `intl.accept_languages`
    /// (for example: `zh-TW,zh;q=0.9,en-US;q=0.8`).
    ///
    /// Guarantees:
    /// - Canonical BCP-47 casing (`zh-TW`, `zh-CN`, `en-US`, `ja-JP`) and `_` -> `-` normalization;
    /// - Strips control characters, semicolons, and malformed tags to prevent header injection;
    /// - Places `interfaceLanguage` first, followed by its primary language subtag fallback (e.g. `zh`, `ja`, `en`),
    ///   then remaining unique user-preferred tags with monotonically decreasing q-weights (`0.9` down to `0.1`).
    public nonisolated static func buildNormalizedAcceptLanguageCSV(
        interfaceLanguage: InterfaceDisplayLanguage,
        preferredLanguages: [String]
    ) -> String {
        var orderedTags: [String] = []
        var seenLowercased = Set<String>()

        func appendIfUnique(_ rawTag: String) {
            guard let normalized = normalizeLanguageTag(rawTag) else { return }
            let key = normalized.lowercased()
            guard seenLowercased.insert(key).inserted else { return }
            orderedTags.append(normalized)
        }

        // 1. Primary interface language always leads the Accept-Language list.
        let primaryTag = interfaceLanguage.rawValue
        appendIfUnique(primaryTag)

        // 2. Immediately append the base language subtag (e.g. `zh-TW` -> `zh`, `ja-JP` -> `ja`, `en-US` -> `en`).
        if let baseSubtag = primaryBaseLanguageSubtag(for: primaryTag) {
            appendIfUnique(baseSubtag)
        }

        // 3. Append user-ordered preferred languages (preserving preference order without duplicates).
        for raw in preferredLanguages {
            appendIfUnique(raw)
        }

        // 4. For non-English primary locales with no English fallback specified, ensure `en-US` fallback.
        if interfaceLanguage != .enUS {
            let hasAnyEnglish = orderedTags.contains { tag in
                let lower = tag.lowercased()
                return lower == "en" || lower.hasPrefix("en-")
            }
            if !hasAnyEnglish {
                appendIfUnique("en-US")
            }
        }

        // Format with integer tenths to avoid floating-point rounding artifacts; floor at q=0.1 (never q=0.0).
        return orderedTags.enumerated().map { index, tag in
            if index == 0 {
                return tag
            }
            let tenths = max(1, 10 - index)
            return "\(tag);q=0.\(tenths)"
        }.joined(separator: ",")
    }

    /// Synchronizes `interfaceLanguage` to `BrowserLocalization` and emits the normalized
    /// `Accept-Language` CSV to CEF via `onApplyAcceptLanguages`.
    @discardableResult
    public func applyLanguagePreferences(
        interfaceLanguage: InterfaceDisplayLanguage,
        preferredLanguages: [String],
        spellCheckEnabled: Bool = true,
        offerPageTranslation: Bool = true
    ) -> LanguagePreferenceSnapshot {
        let cleanedPreferred = preferredLanguages.compactMap { Self.normalizeLanguageTag($0) }
        let effectivePreferred = cleanedPreferred.isEmpty
            ? [interfaceLanguage.rawValue]
            : cleanedPreferred

        let csv = Self.buildNormalizedAcceptLanguageCSV(
            interfaceLanguage: interfaceLanguage,
            preferredLanguages: effectivePreferred
        )

        // Synchronize live macOS UI localization without mutating user-ordered preferred languages.
        localization.setLanguageCode(interfaceLanguage.rawValue, persist: false)

        let snapshot = LanguagePreferenceSnapshot(
            interfaceDisplayLanguage: interfaceLanguage,
            preferredLanguages: effectivePreferred,
            acceptLanguageCSV: csv,
            spellCheckEnabled: spellCheckEnabled,
            offerPageTranslation: offerPageTranslation
        )
        currentLanguageSnapshot = snapshot

        onApplyAcceptLanguages?(csv)
        onApplySpellCheckEnabled?(spellCheckEnabled)
        onApplyOfferPageTranslation?(offerPageTranslation)

        return snapshot
    }

    // MARK: - 2. Download Path Validation, Sanitization & Live Synchronization

    /// Validates and sanitizes a candidate download directory path, rejecting empty paths,
    /// control characters, relative paths, restricted system directories, non-directories,
    /// unwritable locations, and symlink escapes. Invalid paths safely fall back to `~/Downloads`.
    public nonisolated static func validateAndSanitizeDownloadDirectoryPath(
        _ rawPath: String,
        fallbackDirectoryPath: String = BrowserPreferencesStore.defaultDownloadDirectoryPath,
        allowedRootDirectories: [String]? = nil,
        fileManager: FileManager = .default
    ) -> DownloadPathValidationResult {
        let canonicalFallback = canonicalFallbackDirectoryPath(fallbackDirectoryPath)
        let effectiveRoots = (allowedRootDirectories ?? defaultAllowedDownloadRoots(
            defaultDownloadsDirectoryPath: canonicalFallback
        )).map { canonicalDirectoryRoot($0) }

        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return DownloadPathValidationResult(
                resolvedPath: canonicalFallback,
                didFallbackToDefault: true,
                rejectionReason: .emptyPath
            )
        }

        // Reject NUL bytes and ASCII control characters.
        let hasControlCharacter = trimmed.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F
        }
        if hasControlCharacter {
            return DownloadPathValidationResult(
                resolvedPath: canonicalFallback,
                didFallbackToDefault: true,
                rejectionReason: .controlCharacter
            )
        }

        let expanded = (trimmed as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else {
            return DownloadPathValidationResult(
                resolvedPath: canonicalFallback,
                didFallbackToDefault: true,
                rejectionReason: .relativePath
            )
        }

        let standardizedURL = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        let standardizedPath = standardizedURL.path

        // Reject protected macOS system directories explicitly before symlink traversal so
        // system aliases such as `/etc -> /private/etc` report `.restrictedSystemDirectory`.
        if isRestrictedSystemPath(standardizedPath) {
            return DownloadPathValidationResult(
                resolvedPath: canonicalFallback,
                didFallbackToDefault: true,
                rejectionReason: .restrictedSystemDirectory
            )
        }

        // Explicitly inspect the candidate path and its ancestor chain for symlinks escaping
        // safe directories (or dangling symlinks), while allowing macOS system aliases like
        // `/var -> /private/var` and `/tmp -> /private/tmp` that belong to allowed root prefixes.
        if let symlinkReason = detectSymlinkEscape(
            atStandardizedPath: standardizedPath,
            allowedCanonicalRoots: effectiveRoots
        ) {
            return DownloadPathValidationResult(
                resolvedPath: canonicalFallback,
                didFallbackToDefault: true,
                rejectionReason: symlinkReason
            )
        }

        let resolvedPath = standardizedURL.resolvingSymlinksInPath().path

        // Reject protected macOS system directories even if non-symlinked.
        if isRestrictedSystemPath(resolvedPath) {
            return DownloadPathValidationResult(
                resolvedPath: canonicalFallback,
                didFallbackToDefault: true,
                rejectionReason: .restrictedSystemDirectory
            )
        }

        // Ensure resolved canonical path resides inside one of the allowed roots.
        guard isPath(resolvedPath, insideAnyRoot: effectiveRoots) else {
            return DownloadPathValidationResult(
                resolvedPath: canonicalFallback,
                didFallbackToDefault: true,
                rejectionReason: .symlinkEscape
            )
        }

        var isDir: ObjCBool = false
        if fileManager.fileExists(atPath: resolvedPath, isDirectory: &isDir) {
            guard isDir.boolValue else {
                return DownloadPathValidationResult(
                    resolvedPath: canonicalFallback,
                    didFallbackToDefault: true,
                    rejectionReason: .notADirectory
                )
            }
            guard fileManager.isWritableFile(atPath: resolvedPath) else {
                return DownloadPathValidationResult(
                    resolvedPath: canonicalFallback,
                    didFallbackToDefault: true,
                    rejectionReason: .notWritable
                )
            }
            return DownloadPathValidationResult(
                resolvedPath: resolvedPath,
                didFallbackToDefault: false,
                rejectionReason: nil
            )
        }

        // Directory does not exist yet: verify the nearest existing ancestor is a writable directory
        // inside an allowed root and contains no symlink escape.
        var ancestorURL = URL(fileURLWithPath: resolvedPath, isDirectory: true).deletingLastPathComponent()
        while ancestorURL.path != "/" {
            var ancestorIsDir: ObjCBool = false
            if fileManager.fileExists(atPath: ancestorURL.path, isDirectory: &ancestorIsDir) {
                guard ancestorIsDir.boolValue else {
                    return DownloadPathValidationResult(
                        resolvedPath: canonicalFallback,
                        didFallbackToDefault: true,
                        rejectionReason: .notADirectory
                    )
                }
                guard isPath(ancestorURL.path, insideAnyRoot: effectiveRoots) else {
                    return DownloadPathValidationResult(
                        resolvedPath: canonicalFallback,
                        didFallbackToDefault: true,
                        rejectionReason: .symlinkEscape
                    )
                }
                guard fileManager.isWritableFile(atPath: ancestorURL.path) else {
                    return DownloadPathValidationResult(
                        resolvedPath: canonicalFallback,
                        didFallbackToDefault: true,
                        rejectionReason: .notWritable
                    )
                }
                return DownloadPathValidationResult(
                    resolvedPath: resolvedPath,
                    didFallbackToDefault: false,
                    rejectionReason: nil
                )
            }
            ancestorURL.deleteLastPathComponent()
        }

        return DownloadPathValidationResult(
            resolvedPath: canonicalFallback,
            didFallbackToDefault: true,
            rejectionReason: .notWritable
        )
    }

    /// Validates `directoryPath`, updates `DownloadManager.downloadDirectoryPath` and
    /// `DownloadManager.askWhereToSaveBeforeDownload` in real time, and notifies `onApplyDownloadPreferences`.
    @discardableResult
    public func applyDownloadPreferences(
        directoryPath: String,
        askWhereToSaveBeforeDownload: Bool
    ) -> DownloadPreferenceSnapshot {
        let validation = Self.validateAndSanitizeDownloadDirectoryPath(
            directoryPath,
            fallbackDirectoryPath: defaultDownloadsDirectoryPath,
            allowedRootDirectories: allowedDownloadRoots
        )

        if downloadManager.downloadDirectoryPath != validation.resolvedPath {
            downloadManager.downloadDirectoryPath = validation.resolvedPath
        }
        if downloadManager.askWhereToSaveBeforeDownload != askWhereToSaveBeforeDownload {
            downloadManager.askWhereToSaveBeforeDownload = askWhereToSaveBeforeDownload
        }

        let snapshot = DownloadPreferenceSnapshot(
            downloadDirectoryPath: validation.resolvedPath,
            askWhereToSaveBeforeDownload: askWhereToSaveBeforeDownload,
            didFallbackToDefault: validation.didFallbackToDefault,
            rejectionReason: validation.rejectionReason
        )
        currentDownloadSnapshot = snapshot
        onApplyDownloadPreferences?(snapshot)
        return snapshot
    }

    // MARK: - 3. Autofill & Third-Party Password Manager Extension Coordination

    /// Computes effective Chromium / CEF autofill preferences from user Settings toggles and
    /// active third-party password manager extension state.
    ///
    /// When `hasActivePasswordManagerExtension` is `true` and `defaultProviderMode == .extensionPreferred`
    /// (the default), the extension (e.g. Bitwarden) completely replaces Chromium's native password,
    /// address, and payment autofill engine (`credentials_enable_service`, `credentials_enable_autosignin`,
    /// `autofill.profile_enabled`, and `autofill.credit_card_enabled` are all suppressed to `false`)
    /// so no competing native dropdown ever conflicts with Bitwarden. User preferences in Settings
    /// remain preserved and take effect again immediately if the user disables extension takeover
    /// (`defaultProviderMode == .browserBuiltIn`) or disables/removes the extension.
    public nonisolated static func resolveEffectiveAutofillPreferences(
        userOfferToSavePasswords: Bool,
        userAutofillAddresses: Bool,
        userAutofillPayments: Bool,
        hasActivePasswordManagerExtension: Bool
    ) -> CefAutofillPreferences {
        resolveEffectiveAutofillPreferences(
            userOfferToSavePasswords: userOfferToSavePasswords,
            userAutoSignInEnabled: userOfferToSavePasswords,
            userAutofillAddresses: userAutofillAddresses,
            userAutofillPayments: userAutofillPayments,
            hasActivePasswordManagerExtension: hasActivePasswordManagerExtension
        )
    }

    /// Full overload including explicit `userAutoSignInEnabled`, provider mode, payment security,
    /// and incognito controls from Brave-aligned Autofill & Passwords settings.
    public nonisolated static func resolveEffectiveAutofillPreferences(
        userOfferToSavePasswords: Bool,
        userAutoSignInEnabled: Bool,
        userAutofillAddresses: Bool,
        userAutofillPayments: Bool,
        hasActivePasswordManagerExtension: Bool,
        defaultProviderMode: AutofillDefaultProviderMode = .extensionPreferred,
        savePaymentSecurityCodes: Bool = true,
        requireAuthBeforePaymentAutofill: Bool = false,
        allowSitesToCheckPaymentMethods: Bool = true,
        allowAutofillInIncognito: Bool = false
    ) -> CefAutofillPreferences {
        let controlledByExtension = hasActivePasswordManagerExtension
            && (defaultProviderMode == .extensionPreferred)

        let effectiveCredentialsService = controlledByExtension
            ? false
            : userOfferToSavePasswords
        let effectiveAutoSignIn = controlledByExtension
            ? false
            : (userOfferToSavePasswords && userAutoSignInEnabled)
        let effectiveAddresses = controlledByExtension
            ? false
            : userAutofillAddresses
        let effectivePayments = controlledByExtension
            ? false
            : userAutofillPayments

        return CefAutofillPreferences(
            credentialsEnableService: effectiveCredentialsService,
            credentialsEnableAutosignin: effectiveAutoSignIn,
            autofillProfileEnabled: effectiveAddresses,
            autofillCreditCardEnabled: effectivePayments,
            savePaymentSecurityCodes: savePaymentSecurityCodes,
            requireAuthBeforePaymentAutofill: requireAuthBeforePaymentAutofill,
            allowSitesToCheckPaymentMethods: allowSitesToCheckPaymentMethods,
            allowAutofillInIncognito: allowAutofillInIncognito
        )
    }

    /// Selects the preferred default password manager extension from an active list, prioritizing
    /// Bitwarden (stable, then beta, then unpacked Bitwarden) over other password managers.
    public nonisolated static func preferredDefaultPasswordManagerExtension(
        in extensions: [ChromeExtensionRecord]
    ) -> ChromeExtensionRecord? {
        let active = activePasswordManagerExtensions(in: extensions)
        guard !active.isEmpty else { return nil }
        if let bitwardenStable = active.first(where: {
            $0.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "nngceckbapebfimnlniiiahkandclblb"
        }) {
            return bitwardenStable
        }
        if let bitwardenAny = active.first(where: {
            let id = $0.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return bitwardenExtensionIDs.contains(id) || $0.name.lowercased().contains("bitwarden")
        }) {
            return bitwardenAny
        }
        return active.first
    }

    /// Returns `true` if `record` is an **enabled** third-party password manager extension
    /// (matched by canonical Chrome Web Store ID or known password manager name for unpacked builds).
    public nonisolated static func isActivePasswordManagerExtension(_ record: ChromeExtensionRecord) -> Bool {
        guard record.isEnabled else { return false }

        let normalizedID = record.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if knownPasswordManagerExtensionIDs.contains(normalizedID) {
            return true
        }

        let normalizedName = record.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if passwordManagerNameKeywords.contains(where: { normalizedName.contains($0) }) {
            return true
        }

        return false
    }

    /// Filters all currently enabled password manager extensions from an extension list.
    public nonisolated static func activePasswordManagerExtensions(
        in extensions: [ChromeExtensionRecord]
    ) -> [ChromeExtensionRecord] {
        extensions.filter { isActivePasswordManagerExtension($0) }
    }

    /// Returns `true` if at least one third-party password manager extension is currently enabled.
    public nonisolated static func hasActivePasswordManagerExtension(
        in extensions: [ChromeExtensionRecord]
    ) -> Bool {
        extensions.contains { isActivePasswordManagerExtension($0) }
    }

    /// Instance helper forwarding to `Self.resolveEffectiveAutofillPreferences(...)`.
    public func resolveEffectiveAutofillPreferences(
        userOfferToSavePasswords: Bool,
        userAutofillAddresses: Bool,
        userAutofillPayments: Bool,
        hasActivePasswordManagerExtension: Bool
    ) -> CefAutofillPreferences {
        Self.resolveEffectiveAutofillPreferences(
            userOfferToSavePasswords: userOfferToSavePasswords,
            userAutofillAddresses: userAutofillAddresses,
            userAutofillPayments: userAutofillPayments,
            hasActivePasswordManagerExtension: hasActivePasswordManagerExtension
        )
    }

    /// Computes and dispatches effective CEF autofill preferences using explicit toggle inputs
    /// (and optional override for active password manager extension state).
    @discardableResult
    public func applyAutofillPreferences(
        userOfferToSavePasswords: Bool,
        userAutoSignInEnabled: Bool = true,
        userAutofillAddresses: Bool = true,
        userAutofillPayments: Bool = true,
        defaultProviderMode: AutofillDefaultProviderMode? = nil,
        requireAuthBeforePaymentAutofill: Bool? = nil,
        savePaymentSecurityCodes: Bool? = nil,
        allowSitesToCheckPaymentMethods: Bool? = nil,
        allowAutofillInIncognito: Bool? = nil,
        hasActivePasswordManagerExtensionOverride: Bool? = nil
    ) -> CefAutofillPreferences {
        let stored = Self.readUserAutofillToggles(from: preferencesStore)
        let resolvedProviderMode = defaultProviderMode ?? stored.defaultProviderMode
        let resolvedRequireAuth = requireAuthBeforePaymentAutofill ?? stored.requireAuthBeforePaymentAutofill
        let resolvedSaveCvc = savePaymentSecurityCodes ?? stored.savePaymentSecurityCodes
        let resolvedAllowCheckPayment = allowSitesToCheckPaymentMethods ?? stored.allowSitesToCheckPaymentMethods
        let resolvedAllowIncognito = allowAutofillInIncognito ?? stored.allowAutofillInIncognito

        let activeManagers = Self.activePasswordManagerExtensions(in: installedExtensionsProvider())
        let hasActiveManager = hasActivePasswordManagerExtensionOverride ?? !activeManagers.isEmpty
        let primaryManager = hasActivePasswordManagerExtensionOverride == false
            ? nil
            : Self.preferredDefaultPasswordManagerExtension(in: activeManagers)
        let extensionControls = hasActiveManager && (resolvedProviderMode == .extensionPreferred)

        isPasswordManagerExtensionActive = hasActiveManager
        isExtensionControllingAutofill = extensionControls
        self.defaultProviderMode = resolvedProviderMode
        primaryDefaultAutofillExtension = primaryManager
        activePasswordManagerExtensionNames = hasActivePasswordManagerExtensionOverride == false
            ? []
            : activeManagers.map(\.name)

        lastObservedUserAutofillToggles = ObservedUserAutofillToggles(
            offerToSavePasswords: userOfferToSavePasswords,
            autoSignInEnabled: userAutoSignInEnabled,
            autofillAddressesEnabled: userAutofillAddresses,
            paymentAutofillEnabled: userAutofillPayments,
            defaultProviderMode: resolvedProviderMode,
            requireAuthBeforePaymentAutofill: resolvedRequireAuth,
            savePaymentSecurityCodes: resolvedSaveCvc,
            allowSitesToCheckPaymentMethods: resolvedAllowCheckPayment,
            allowAutofillInIncognito: resolvedAllowIncognito
        )

        let resolved = Self.resolveEffectiveAutofillPreferences(
            userOfferToSavePasswords: userOfferToSavePasswords,
            userAutoSignInEnabled: userAutoSignInEnabled,
            userAutofillAddresses: userAutofillAddresses,
            userAutofillPayments: userAutofillPayments,
            hasActivePasswordManagerExtension: hasActiveManager,
            defaultProviderMode: resolvedProviderMode,
            savePaymentSecurityCodes: resolvedSaveCvc,
            requireAuthBeforePaymentAutofill: resolvedRequireAuth,
            allowSitesToCheckPaymentMethods: resolvedAllowCheckPayment,
            allowAutofillInIncognito: resolvedAllowIncognito
        )
        currentAutofillPreferences = resolved
        onApplyCefAutofillPreferences?(resolved)
        return resolved
    }

    /// Re-reads user autofill toggles from `BrowserPreferencesStore` and active extension status
    /// from `installedExtensionsProvider`, then applies the effective `CefAutofillPreferences`.
    @discardableResult
    public func refreshAutofillPreferences() -> CefAutofillPreferences {
        let toggles = Self.readUserAutofillToggles(from: preferencesStore)
        return applyAutofillPreferences(
            userOfferToSavePasswords: toggles.offerToSavePasswords,
            userAutoSignInEnabled: toggles.autoSignInEnabled,
            userAutofillAddresses: toggles.autofillAddressesEnabled,
            userAutofillPayments: toggles.paymentAutofillEnabled,
            defaultProviderMode: toggles.defaultProviderMode,
            requireAuthBeforePaymentAutofill: toggles.requireAuthBeforePaymentAutofill,
            savePaymentSecurityCodes: toggles.savePaymentSecurityCodes,
            allowSitesToCheckPaymentMethods: toggles.allowSitesToCheckPaymentMethods,
            allowAutofillInIncognito: toggles.allowAutofillInIncognito
        )
    }

    // MARK: - Notification Registration & Handlers

    private func registerObservers() {
        // 1. Language preference changes.
        let langToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeLanguagesNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let interfaceRaw = notification.userInfo?[BrowserPreferencesBroadcast.interfaceDisplayLanguageUserInfoKey] as? String
            let preferred = notification.userInfo?[BrowserPreferencesBroadcast.preferredLanguagesUserInfoKey] as? [String]
            let spellCheck = notification.userInfo?[BrowserPreferencesBroadcast.spellCheckEnabledUserInfoKey] as? Bool
            let offerTranslate = notification.userInfo?[BrowserPreferencesBroadcast.offerPageTranslationUserInfoKey] as? Bool

            Self.runOnMainActor {
                self?.handleLanguagesNotification(
                    interfaceLanguageRaw: interfaceRaw,
                    preferredLanguages: preferred,
                    spellCheckEnabled: spellCheck,
                    offerPageTranslation: offerTranslate
                )
            }
        }
        observerBox.add(langToken)

        // 2. Download preference changes.
        let downloadToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeDownloadPreferencesNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let directoryPath = notification.userInfo?[BrowserPreferencesBroadcast.downloadDirectoryPathUserInfoKey] as? String
            let askBeforeSave = notification.userInfo?[BrowserPreferencesBroadcast.askWhereToSaveBeforeDownloadUserInfoKey] as? Bool

            Self.runOnMainActor {
                self?.handleDownloadNotification(
                    directoryPath: directoryPath,
                    askWhereToSaveBeforeDownload: askBeforeSave
                )
            }
        }
        observerBox.add(downloadToken)

        // 3. Explicit autofill preference broadcast.
        let autofillToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeAutofillPreferencesNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let offerSave = notification.userInfo?[BrowserPreferencesBroadcast.offerToSavePasswordsUserInfoKey] as? Bool
            let autoSignIn = notification.userInfo?[BrowserPreferencesBroadcast.autoSignInEnabledUserInfoKey] as? Bool
            let autofillAddresses = notification.userInfo?[BrowserPreferencesBroadcast.autofillAddressesEnabledUserInfoKey] as? Bool
            let paymentAutofill = notification.userInfo?[BrowserPreferencesBroadcast.paymentAutofillEnabledUserInfoKey] as? Bool
            let providerRaw = notification.userInfo?[BrowserPreferencesBroadcast.defaultAutofillProviderModeUserInfoKey] as? String
            let providerMode = providerRaw.flatMap(AutofillDefaultProviderMode.init(rawValue:))
            let requireAuth = notification.userInfo?[BrowserPreferencesBroadcast.requireAuthBeforePaymentAutofillUserInfoKey] as? Bool
            let saveCvc = notification.userInfo?[BrowserPreferencesBroadcast.savePaymentSecurityCodesUserInfoKey] as? Bool
            let allowCheckPayment = notification.userInfo?[BrowserPreferencesBroadcast.allowSitesToCheckPaymentMethodsUserInfoKey] as? Bool
            let allowIncognito = notification.userInfo?[BrowserPreferencesBroadcast.allowAutofillInIncognitoUserInfoKey] as? Bool

            Self.runOnMainActor {
                self?.handleAutofillNotification(
                    offerToSavePasswords: offerSave,
                    autoSignInEnabled: autoSignIn,
                    autofillAddressesEnabled: autofillAddresses,
                    paymentAutofillEnabled: paymentAutofill,
                    defaultProviderMode: providerMode,
                    requireAuthBeforePaymentAutofill: requireAuth,
                    savePaymentSecurityCodes: saveCvc,
                    allowSitesToCheckPaymentMethods: allowCheckPayment,
                    allowAutofillInIncognito: allowIncognito
                )
            }
        }
        observerBox.add(autofillToken)

        // 4. Extension enable/disable/install/remove changes (Bitwarden / 1Password coordination).
        let extensionsToken = notificationCenter.addObserver(
            forName: .prismExtensionsDidChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Self.runOnMainActor {
                self?.refreshAutofillPreferences()
            }
        }
        observerBox.add(extensionsToken)

        // 5. Fallback observation on UserDefaults for Settings toggles persisted directly to UserDefaults.
        // Foundation always posts `UserDefaults.didChangeNotification` on `NotificationCenter.default`,
        // so register and unregister explicitly against `.default` in the RAII observer box.
        if let observedDefaults = preferencesStore.userDefaults {
            let defaultsToken = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification,
                object: observedDefaults,
                queue: nil
            ) { [weak self] _ in
                Self.runOnMainActor {
                    self?.handleUserDefaultsChangedIfAutofillMutated()
                }
            }
            observerBox.add(defaultsToken, on: .default)
        }
    }

    private func handleLanguagesNotification(
        interfaceLanguageRaw: String?,
        preferredLanguages: [String]?,
        spellCheckEnabled: Bool?,
        offerPageTranslation: Bool?
    ) {
        let resolvedPreferred = (preferredLanguages?.isEmpty == false)
            ? preferredLanguages!
            : preferencesStore.loadPreferredLanguages()

        let resolvedInterface: InterfaceDisplayLanguage
        if let interfaceLanguageRaw, let parsed = InterfaceDisplayLanguage(rawValue: interfaceLanguageRaw) {
            resolvedInterface = parsed
        } else if let first = resolvedPreferred.first {
            resolvedInterface = InterfaceDisplayLanguage.from(languageCode: first)
        } else {
            resolvedInterface = preferencesStore.loadInterfaceDisplayLanguage()
        }

        let resolvedSpellCheck = spellCheckEnabled ?? preferencesStore.loadBool(
            forKey: BrowserPreferencesStore.Keys.spellCheckEnabled,
            default: true
        )
        let resolvedOfferTranslate = offerPageTranslation ?? preferencesStore.loadBool(
            forKey: BrowserPreferencesStore.Keys.offerPageTranslation,
            default: true
        )

        applyLanguagePreferences(
            interfaceLanguage: resolvedInterface,
            preferredLanguages: resolvedPreferred,
            spellCheckEnabled: resolvedSpellCheck,
            offerPageTranslation: resolvedOfferTranslate
        )
    }

    private func handleDownloadNotification(
        directoryPath: String?,
        askWhereToSaveBeforeDownload: Bool?
    ) {
        let rawPath = directoryPath ?? preferencesStore.loadDownloadDirectoryPath()
        let askBeforeSave = askWhereToSaveBeforeDownload ?? preferencesStore.loadBool(
            forKey: BrowserPreferencesStore.Keys.askWhereToSaveBeforeDownload,
            default: false
        )
        applyDownloadPreferences(
            directoryPath: rawPath,
            askWhereToSaveBeforeDownload: askBeforeSave
        )
    }

    private func handleAutofillNotification(
        offerToSavePasswords: Bool?,
        autoSignInEnabled: Bool?,
        autofillAddressesEnabled: Bool?,
        paymentAutofillEnabled: Bool?,
        defaultProviderMode: AutofillDefaultProviderMode?,
        requireAuthBeforePaymentAutofill: Bool?,
        savePaymentSecurityCodes: Bool?,
        allowSitesToCheckPaymentMethods: Bool?,
        allowAutofillInIncognito: Bool?
    ) {
        let stored = Self.readUserAutofillToggles(from: preferencesStore)
        applyAutofillPreferences(
            userOfferToSavePasswords: offerToSavePasswords ?? stored.offerToSavePasswords,
            userAutoSignInEnabled: autoSignInEnabled ?? stored.autoSignInEnabled,
            userAutofillAddresses: autofillAddressesEnabled ?? stored.autofillAddressesEnabled,
            userAutofillPayments: paymentAutofillEnabled ?? stored.paymentAutofillEnabled,
            defaultProviderMode: defaultProviderMode ?? stored.defaultProviderMode,
            requireAuthBeforePaymentAutofill: requireAuthBeforePaymentAutofill ?? stored.requireAuthBeforePaymentAutofill,
            savePaymentSecurityCodes: savePaymentSecurityCodes ?? stored.savePaymentSecurityCodes,
            allowSitesToCheckPaymentMethods: allowSitesToCheckPaymentMethods ?? stored.allowSitesToCheckPaymentMethods,
            allowAutofillInIncognito: allowAutofillInIncognito ?? stored.allowAutofillInIncognito
        )
    }

    private func handleUserDefaultsChangedIfAutofillMutated() {
        let latest = Self.readUserAutofillToggles(from: preferencesStore)
        guard latest != lastObservedUserAutofillToggles else { return }
        applyAutofillPreferences(
            userOfferToSavePasswords: latest.offerToSavePasswords,
            userAutoSignInEnabled: latest.autoSignInEnabled,
            userAutofillAddresses: latest.autofillAddressesEnabled,
            userAutofillPayments: latest.paymentAutofillEnabled,
            defaultProviderMode: latest.defaultProviderMode,
            requireAuthBeforePaymentAutofill: latest.requireAuthBeforePaymentAutofill,
            savePaymentSecurityCodes: latest.savePaymentSecurityCodes,
            allowSitesToCheckPaymentMethods: latest.allowSitesToCheckPaymentMethods,
            allowAutofillInIncognito: latest.allowAutofillInIncognito
        )
    }

    // MARK: - Private Helpers

    private nonisolated static func runOnMainActor(_ work: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                work()
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    work()
                }
            }
        }
    }

    private static func readUserAutofillToggles(
        from store: BrowserPreferencesStore
    ) -> ObservedUserAutofillToggles {
        ObservedUserAutofillToggles(
            offerToSavePasswords: store.loadBool(
                forKey: BrowserPreferencesStore.Keys.offerToSavePasswords,
                default: true
            ),
            autoSignInEnabled: store.loadBool(
                forKey: BrowserPreferencesStore.Keys.autoSignInEnabled,
                default: true
            ),
            autofillAddressesEnabled: store.loadBool(
                forKey: autofillAddressesEnabledDefaultsKey,
                default: true
            ),
            paymentAutofillEnabled: store.loadBool(
                forKey: BrowserPreferencesStore.Keys.paymentAutofillEnabled,
                default: true
            ),
            defaultProviderMode: store.loadDefaultAutofillProviderMode(),
            requireAuthBeforePaymentAutofill: store.loadBool(
                forKey: BrowserPreferencesStore.Keys.requireAuthBeforePaymentAutofill,
                default: false
            ),
            savePaymentSecurityCodes: store.loadBool(
                forKey: BrowserPreferencesStore.Keys.savePaymentSecurityCodes,
                default: true
            ),
            allowSitesToCheckPaymentMethods: store.loadBool(
                forKey: BrowserPreferencesStore.Keys.allowSitesToCheckPaymentMethods,
                default: true
            ),
            allowAutofillInIncognito: store.loadBool(
                forKey: BrowserPreferencesStore.Keys.allowAutofillInIncognito,
                default: false
            )
        )
    }

    private nonisolated static func normalizeLanguageTag(_ raw: String) -> String? {
        // Strip any trailing quality parameter (e.g. "zh-TW;q=0.9") or header injection attempts.
        let beforeSemicolon = raw.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first
            .map(String.init) ?? raw
        let trimmed = beforeSemicolon
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")

        guard !trimmed.isEmpty, trimmed.count <= 35 else { return nil }

        let parts = trimmed.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty else { return nil }

        // Validate primary language subtag: 2..3 ASCII letters.
        let primary = parts[0].lowercased()
        guard (2...3).contains(primary.count),
              primary.unicodeScalars.allSatisfy({ ($0.value >= 97 && $0.value <= 122) })
        else {
            return nil
        }

        var normalizedParts: [String] = [primary]
        for subtag in parts.dropFirst() {
            guard !subtag.isEmpty,
                  subtag.count <= 8,
                  subtag.unicodeScalars.allSatisfy({ scalar in
                      (scalar.value >= 65 && scalar.value <= 90)
                          || (scalar.value >= 97 && scalar.value <= 122)
                          || (scalar.value >= 48 && scalar.value <= 57)
                  })
            else {
                return nil
            }
            if subtag.count == 2 && subtag.unicodeScalars.allSatisfy({ $0.value >= 65 && $0.value <= 122 }) {
                // ISO 3166-1 region subtag (e.g. TW, CN, US, JP).
                normalizedParts.append(subtag.uppercased())
            } else if subtag.count == 4 && subtag.unicodeScalars.allSatisfy({ $0.value >= 65 && $0.value <= 122 }) {
                // ISO 15924 script subtag (e.g. Hant, Hans).
                let lower = subtag.lowercased()
                normalizedParts.append(lower.prefix(1).uppercased() + lower.dropFirst())
            } else {
                normalizedParts.append(subtag.lowercased())
            }
        }

        return normalizedParts.joined(separator: "-")
    }

    private nonisolated static func primaryBaseLanguageSubtag(for normalizedTag: String) -> String? {
        guard let dashIndex = normalizedTag.firstIndex(of: "-") else { return nil }
        let base = String(normalizedTag[..<dashIndex]).lowercased()
        return base.isEmpty ? nil : base
    }

    private nonisolated static func canonicalFallbackDirectoryPath(_ rawFallback: String) -> String {
        let expanded = (rawFallback.trimmingCharacters(in: .whitespacesAndNewlines) as NSString)
            .expandingTildeInPath
        let effective = expanded.isEmpty
            ? (NSHomeDirectory() as NSString).appendingPathComponent("Downloads")
            : expanded
        return URL(fileURLWithPath: effective, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
    }

    private nonisolated static func canonicalDirectoryRoot(_ rawRoot: String) -> String {
        let expanded = (rawRoot as NSString).expandingTildeInPath
        let resolved = URL(fileURLWithPath: expanded, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
        if resolved.count > 1 && resolved.hasSuffix("/") {
            return String(resolved.dropLast())
        }
        return resolved
    }

    private nonisolated static func defaultAllowedDownloadRoots(
        defaultDownloadsDirectoryPath: String
    ) -> [String] {
        var candidates: [String] = [
            NSHomeDirectory(),
            defaultDownloadsDirectoryPath,
            FileManager.default.temporaryDirectory.path,
            "/Volumes",
        ]
        if let downloadsURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            candidates.append(downloadsURL.path)
        }
        var seen = Set<String>()
        var roots: [String] = []
        for candidate in candidates {
            let canonical = canonicalDirectoryRoot(candidate)
            if !canonical.isEmpty, seen.insert(canonical).inserted {
                roots.append(canonical)
            }
        }
        return roots
    }

    private nonisolated static func isPath(_ path: String, insideAnyRoot roots: [String]) -> Bool {
        let cleanPath = (path.count > 1 && path.hasSuffix("/")) ? String(path.dropLast()) : path
        for root in roots {
            if cleanPath == root {
                return true
            }
            let prefix = root.hasSuffix("/") ? root : root + "/"
            if cleanPath.hasPrefix(prefix) {
                return true
            }
        }
        return false
    }

    private nonisolated static func isRestrictedSystemPath(_ canonicalPath: String) -> Bool {
        let clean = (canonicalPath.count > 1 && canonicalPath.hasSuffix("/"))
            ? String(canonicalPath.dropLast())
            : canonicalPath
        for prefix in restrictedSystemPathPrefixes {
            if clean == prefix || clean.hasPrefix(prefix + "/") {
                return true
            }
        }
        return false
    }

    private nonisolated static func isPathSymbolicLink(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            return false
        }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    /// Walks every path component of `standardizedPath` to detect user-created symlinks
    /// (including dangling symlinks and parent-directory symlink escapes).
    ///
    /// macOS top-level OS aliases (`/tmp -> /private/tmp`, `/var -> /private/var`) are permitted
    /// only when they map into an allowed canonical root (such as `FileManager.default.temporaryDirectory`).
    private nonisolated static func detectSymlinkEscape(
        atStandardizedPath standardizedPath: String,
        allowedCanonicalRoots: [String]
    ) -> DownloadPathRejectionReason? {
        let macOSSystemRootAliases: Set<String> = ["/tmp", "/var"]
        let components = (standardizedPath as NSString).pathComponents
        var runningPath = ""

        for component in components {
            if component == "/" {
                runningPath = "/"
                continue
            }
            if runningPath == "/" {
                runningPath = "/" + component
            } else {
                runningPath += "/" + component
            }

            if isPathSymbolicLink(runningPath) {
                // Allow macOS top-level `/var` or `/tmp` system symlinks only if the resolved
                // full path stays inside an allowed root.
                if macOSSystemRootAliases.contains(runningPath) {
                    continue
                }
                return .symlinkEscape
            }
        }

        // Also check whether the target itself resolves outside all allowed roots.
        let resolvedFullPath = URL(fileURLWithPath: standardizedPath, isDirectory: true)
            .resolvingSymlinksInPath()
            .path
        if isRestrictedSystemPath(resolvedFullPath) {
            return .restrictedSystemDirectory
        }
        if !isPath(resolvedFullPath, insideAnyRoot: allowedCanonicalRoots) {
            return .symlinkEscape
        }
        return nil
    }
}
