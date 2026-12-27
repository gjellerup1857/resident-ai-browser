import Foundation
import PrismCoreService
import PrismSecurity

public enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    case aiEngines = "ai_engines"
    case appearance = "appearance"
    case security = "security"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .aiEngines:
            return "AI Engines & Keys"
        case .appearance:
            return "外觀與側邊欄"
        case .security:
            return "Security & Expert Mode"
        }
    }

    public var symbolName: String {
        switch self {
        case .aiEngines:
            return "key.horizontal.fill"
        case .appearance:
            return "sidebar.right"
        case .security:
            return "lock.shield.fill"
        }
    }
}

/// Metadata descriptor for each provider key displayed in Settings -> AI Engines & Keys.
public struct ProviderKeyDescriptor: Identifiable, Sendable, Equatable {
    public let identifier: SecretKeyIdentifier
    public let title: String
    public let subtitle: String
    public let placeholder: String

    public var id: String { identifier.accountName }

    public static let allProviders: [ProviderKeyDescriptor] = [
        ProviderKeyDescriptor(
            identifier: .openRouterOAuthToken,
            title: "OpenRouter Free Engine (OAuth)",
            subtitle: "100ms :free model pool failover; stored strictly in macOS Keychain.",
            placeholder: "Paste OpenRouter OAuth token or API key"
        ),
        ProviderKeyDescriptor(
            identifier: .openAiApiKey,
            title: "OpenAI (BYOK)",
            subtitle: "Direct GPT API access; never written to JSON or SQLite.",
            placeholder: "sk-..."
        ),
        ProviderKeyDescriptor(
            identifier: .anthropicApiKey,
            title: "Anthropic (BYOK)",
            subtitle: "Direct Claude API access via macOS Keychain.",
            placeholder: "sk-ant-..."
        ),
        ProviderKeyDescriptor(
            identifier: .geminiApiKey,
            title: "Google Gemini (BYOK)",
            subtitle: "Direct Gemini API access via macOS Keychain.",
            placeholder: "AIza..."
        ),
        ProviderKeyDescriptor(
            identifier: .deepSeekApiKey,
            title: "DeepSeek (BYOK)",
            subtitle: "Direct DeepSeek API access via macOS Keychain.",
            placeholder: "sk-..."
        ),
        ProviderKeyDescriptor(
            identifier: .groqApiKey,
            title: "Groq (BYOK)",
            subtitle: "Ultra-low latency inference via macOS Keychain.",
            placeholder: "gsk_..."
        ),
    ]
}

/// ViewModel backing the native macOS Settings window (`Cmd+,`).
///
/// Security invariants:
/// - All API keys / OAuth tokens are read and written EXCLUSIVELY through `PrismKeychainStore`.
/// - Secret values are never pre-populated in UI text fields and never written to JSON/SQLite/UserDefaults.
/// - Any relaxation of `SecurityPolicyConfig` MUST pass through `PrismCoreService.updateSecurityPolicyWithHumanAuth`
///   (Touch ID / macOS system password).
@MainActor
public final class SettingsViewModel: ObservableObject {
    public static let defaultOllamaEndpoint = "http://127.0.0.1:11434"
    public static let defaultHibernationIdleMinutes: Int = 15
    public static let minHibernationIdleMinutes: Int = 1
    public static let maxHibernationIdleMinutes: Int = 120

    private static let ollamaDefaultsKey = "com.projectprism.browser.ollamaEndpoint"
    private static let sidePanelEnabledDefaultsKey = "com.projectprism.browser.sidePanelEnabled"
    private static let sidePanelDefaultAiReadDefaultsKey = "com.projectprism.browser.sidePanelDefaultAiRead"
    private static let hibernationEnabledDefaultsKey = "com.projectprism.browser.tabHibernationEnabled"
    private static let hibernationIdleMinutesDefaultsKey = "com.projectprism.browser.tabHibernationIdleMinutes"

    @Published public var selectedTab: SettingsTab = .aiEngines

    // AI Engine & Keychain State (presence-only; plaintext secrets are never exposed to UI state)
    @Published public private(set) var configuredKeys: Set<SecretKeyIdentifier> = []
    @Published public var draftInputs: [SecretKeyIdentifier: String] = [:]
    @Published public var ollamaEndpoint: String
    @Published public private(set) var keyStatusMessage: String?
    @Published public private(set) var keyErrorMessage: String?

    // Appearance, Native 44px Side Panel Rail & Stateful Tab Hibernation
    @Published public var isSidePanelEnabled: Bool
    @Published public var defaultSidePanelAiReadEnabled: Bool
    @Published public var isTabHibernationEnabled: Bool
    @Published public var tabHibernationIdleMinutes: Int
    @Published public private(set) var appearanceStatusMessage: String?

    // Security & Expert Mode State
    @Published public private(set) var activePolicy: SecurityPolicyConfig
    @Published public var draftPolicy: SecurityPolicyConfig
    @Published public var newAllowlistDomain: String = ""
    @Published public var isAuthenticating: Bool = false
    @Published public private(set) var securityStatusMessage: String?
    @Published public private(set) var securityErrorMessage: String?

    public let coreService: PrismCoreService
    public let keychainStore: PrismKeychainStore
    public let authGate: LocalAuthGate
    private let preferencesStore: UserDefaults?
    private let notificationCenter: NotificationCenter

    public var isGuardRelaxed: Bool {
        activePolicy.isGuardRelaxed
    }

    public init(
        coreService: PrismCoreService,
        keychainStore: PrismKeychainStore = .system(),
        authGate: LocalAuthGate = .live,
        preferencesStore: UserDefaults? = .standard,
        notificationCenter: NotificationCenter = .default
    ) {
        self.coreService = coreService
        self.keychainStore = keychainStore
        self.authGate = authGate
        self.preferencesStore = preferencesStore
        self.notificationCenter = notificationCenter

        let currentPolicy = coreService.getSecurityPolicy()
        self.activePolicy = currentPolicy
        self.draftPolicy = currentPolicy

        let savedOllama = preferencesStore?.string(forKey: Self.ollamaDefaultsKey)
        self.ollamaEndpoint = Self.sanitizeOllamaEndpoint(savedOllama) ?? Self.defaultOllamaEndpoint

        if let store = preferencesStore, store.object(forKey: Self.sidePanelEnabledDefaultsKey) != nil {
            self.isSidePanelEnabled = store.bool(forKey: Self.sidePanelEnabledDefaultsKey)
        } else {
            self.isSidePanelEnabled = true
        }

        if let store = preferencesStore, store.object(forKey: Self.sidePanelDefaultAiReadDefaultsKey) != nil {
            self.defaultSidePanelAiReadEnabled = store.bool(forKey: Self.sidePanelDefaultAiReadDefaultsKey)
        } else {
            self.defaultSidePanelAiReadEnabled = true
        }

        if let store = preferencesStore, store.object(forKey: Self.hibernationEnabledDefaultsKey) != nil {
            self.isTabHibernationEnabled = store.bool(forKey: Self.hibernationEnabledDefaultsKey)
        } else {
            self.isTabHibernationEnabled = true
        }

        if let store = preferencesStore, store.object(forKey: Self.hibernationIdleMinutesDefaultsKey) != nil {
            let storedMinutes = store.integer(forKey: Self.hibernationIdleMinutesDefaultsKey)
            self.tabHibernationIdleMinutes = Self.clampIdleMinutes(storedMinutes)
        } else {
            self.tabHibernationIdleMinutes = Self.defaultHibernationIdleMinutes
        }

        refreshKeychainStatuses()
    }

    // MARK: - Appearance, Side Panel & Tab Hibernation Controls

    /// One-click master toggle for the 44px Native Side Panel Rail across all open windows.
    /// Turning this off immediately broadcasts physical CEF teardown (zero retained RAM).
    public func setSidePanelEnabled(_ enabled: Bool) {
        isSidePanelEnabled = enabled
        preferencesStore?.set(enabled, forKey: Self.sidePanelEnabledDefaultsKey)
        SidePanelPreferencesBroadcast.postFeatureEnabledChanged(enabled, center: notificationCenter)
        appearanceStatusMessage = enabled
            ? "原生 44px 側邊欄已啟用。"
            : "原生側邊欄已關閉並立即物理釋放獨立 WebContents RAM。"
    }

    /// Updates the default `Allow AI Read` permission for `@sidepanel` across all open windows.
    public func setDefaultSidePanelAiReadEnabled(_ enabled: Bool) {
        defaultSidePanelAiReadEnabled = enabled
        preferencesStore?.set(enabled, forKey: Self.sidePanelDefaultAiReadDefaultsKey)
        SidePanelPreferencesBroadcast.postDefaultAiReadChanged(enabled, center: notificationCenter)
        appearanceStatusMessage = enabled
            ? "側邊欄 Allow AI Read 預設已開啟。"
            : "側邊欄 Allow AI Read 預設已關閉（AI 無法讀取側邊欄內容）。"
    }

    /// Enables or disables automatic idle / memory-pressure stateful tab hibernation.
    public func setTabHibernationEnabled(_ enabled: Bool) {
        isTabHibernationEnabled = enabled
        preferencesStore?.set(enabled, forKey: Self.hibernationEnabledDefaultsKey)
        postHibernationConfigurationChanged()
        appearanceStatusMessage = enabled
            ? "狀態保留分頁休眠已啟用（門檻 \(tabHibernationIdleMinutes) 分鐘與系統記憶體壓力）。"
            : "自動分頁休眠已暫停（已休眠分頁點擊仍可 < 300ms 喚醒）。"
    }

    /// Updates the idle hibernation timeout in minutes (default 15 min, clamped to 1...120 min).
    public func setTabHibernationIdleMinutes(_ minutes: Int) {
        let clamped = Self.clampIdleMinutes(minutes)
        tabHibernationIdleMinutes = clamped
        preferencesStore?.set(clamped, forKey: Self.hibernationIdleMinutesDefaultsKey)
        postHibernationConfigurationChanged()
        appearanceStatusMessage = "分頁閒置休眠門檻已設為 \(clamped) 分鐘（\(clamped * 60) 秒）。"
    }

    private func postHibernationConfigurationChanged() {
        notificationCenter.post(
            name: TabHibernationCoordinator.configurationDidChangeNotification,
            object: nil,
            userInfo: [
                TabHibernationCoordinator.enabledUserInfoKey: isTabHibernationEnabled,
                TabHibernationCoordinator.idleTimeoutSecondsUserInfoKey: TimeInterval(tabHibernationIdleMinutes * 60),
            ]
        )
    }

    private static func clampIdleMinutes(_ raw: Int) -> Int {
        min(max(raw, minHibernationIdleMinutes), maxHibernationIdleMinutes)
    }

    // MARK: - AI Engine Keys (macOS Keychain ONLY)

    public func refreshKeychainStatuses() {
        let candidates = ProviderKeyDescriptor.allProviders.map(\.identifier)
        do {
            configuredKeys = try keychainStore.configuredIdentifiers(in: candidates)
            keyErrorMessage = nil
        } catch {
            keyErrorMessage = error.localizedDescription
        }
    }

    public func isSecretConfigured(_ identifier: SecretKeyIdentifier) -> Bool {
        configuredKeys.contains(identifier)
    }

    @discardableResult
    public func saveSecret(_ rawValue: String, for identifier: SecretKeyIdentifier) -> Bool {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            keyErrorMessage = "Enter a non-empty key before saving to macOS Keychain."
            keyStatusMessage = nil
            return false
        }

        do {
            try keychainStore.setSecret(trimmed, for: identifier)
            // Immediately clear draft input so plaintext does not linger in UI memory.
            draftInputs[identifier] = ""
            configuredKeys.insert(identifier)
            keyErrorMessage = nil
            keyStatusMessage = "\(identifier.displayName) saved securely to macOS Keychain."
            return true
        } catch {
            keyErrorMessage = error.localizedDescription
            keyStatusMessage = nil
            return false
        }
    }

    @discardableResult
    public func saveDraftSecret(for identifier: SecretKeyIdentifier) -> Bool {
        let draft = draftInputs[identifier] ?? ""
        return saveSecret(draft, for: identifier)
    }

    @discardableResult
    public func clearSecret(for identifier: SecretKeyIdentifier) -> Bool {
        do {
            try keychainStore.deleteSecret(for: identifier)
            draftInputs[identifier] = ""
            configuredKeys.remove(identifier)
            keyErrorMessage = nil
            keyStatusMessage = "\(identifier.displayName) removed from macOS Keychain."
            return true
        } catch {
            keyErrorMessage = error.localizedDescription
            keyStatusMessage = nil
            return false
        }
    }

    @discardableResult
    public func saveOllamaEndpoint(_ rawEndpoint: String) -> Bool {
        guard let sanitized = Self.sanitizeOllamaEndpoint(rawEndpoint) else {
            keyErrorMessage = "Ollama endpoint must be a valid http:// or https:// URL without embedded credentials."
            keyStatusMessage = nil
            return false
        }
        ollamaEndpoint = sanitized
        preferencesStore?.set(sanitized, forKey: Self.ollamaDefaultsKey)
        keyErrorMessage = nil
        keyStatusMessage = "Local Ollama endpoint updated to \(sanitized)."
        return true
    }

    private static func sanitizeOllamaEndpoint(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = components.host, !host.isEmpty,
              components.user == nil,
              components.password == nil
        else {
            return nil
        }
        return components.url?.absoluteString
    }

    // MARK: - Security Policy & Expert Mode (Touch ID / LocalAuthentication Gate)

    public func refreshSecurityPolicy() {
        let latest = coreService.getSecurityPolicy()
        activePolicy = latest
        draftPolicy = latest
    }

    public func addDraftAllowlistDomain() {
        let normalized = newAllowlistDomain
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalized.isEmpty else { return }
        if !draftPolicy.userAllowlistDomains.contains(normalized) {
            draftPolicy.userAllowlistDomains.append(normalized)
        }
        newAllowlistDomain = ""
    }

    public func removeDraftAllowlistDomain(_ domain: String) {
        draftPolicy.userAllowlistDomains.removeAll { $0 == domain }
    }

    /// Applies `draftPolicy` (or an explicit config) through macOS Touch ID / system password verification.
    @discardableResult
    public func applySecurityPolicy(
        _ proposed: SecurityPolicyConfig? = nil,
        reason: String = "Authenticate to modify Project Prism security protections"
    ) async -> Bool {
        let targetConfig = proposed ?? draftPolicy
        isAuthenticating = true
        securityErrorMessage = nil
        securityStatusMessage = nil
        defer { isAuthenticating = false }

        do {
            try await coreService.updateSecurityPolicyWithHumanAuth(
                config: targetConfig,
                authGate: authGate,
                reason: reason
            )
            let applied = coreService.getSecurityPolicy()
            activePolicy = applied
            draftPolicy = applied
            securityStatusMessage = applied.isGuardRelaxed
                ? "Expert security policy applied. GUARD RELAXED badge is now active."
                : "Security policy updated (Safe-by-Default active)."
            SecurityPolicyBroadcast.postDidChange(center: notificationCenter)
            return true
        } catch {
            // Revert draft to the authoritative Rust policy so UI never shows unapplied relaxations.
            let authoritative = coreService.getSecurityPolicy()
            activePolicy = authoritative
            draftPolicy = authoritative
            securityErrorMessage = error.localizedDescription
            SecurityPolicyBroadcast.postDidChange(center: notificationCenter)
            return false
        }
    }

    /// Restores Safe-by-Default protections immediately without lowering security.
    public func restoreSafeDefaults() {
        coreService.revertToSafeDefaultSecurityPolicy()
        let restored = coreService.getSecurityPolicy()
        activePolicy = restored
        draftPolicy = restored
        securityErrorMessage = nil
        securityStatusMessage = "Restored Safe-by-Default security protections."
        SecurityPolicyBroadcast.postDidChange(center: notificationCenter)
    }
}
