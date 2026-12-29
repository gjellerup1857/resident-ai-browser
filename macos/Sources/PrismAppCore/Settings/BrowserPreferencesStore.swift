import AppKit
import Foundation
import PrismSecurity

// MARK: - Core Browser Preferences Models

/// User-selectable browser theme mode applied natively via `NSApplication.appearance`.
public enum BrowserThemeMode: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system:
            return "跟隨系統"
        case .light:
            return "淺色"
        case .dark:
            return "深色"
        }
    }

    public var nsAppearance: NSAppearance? {
        switch self {
        case .system:
            return nil
        case .light:
            return NSAppearance(named: .aqua)
        case .dark:
            return NSAppearance(named: .darkAqua)
        }
    }

    /// Immediately applies the selected theme mode to the running macOS application (if initialized).
    @MainActor
    public func applyToApplication() {
        NSApp?.appearance = nsAppearance
    }
}

/// Startup page behavior when launching Project Prism.
public enum StartupPageBehavior: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case newTab
    case continueLastSession
    case specificPages

    /// Convenience alias aligned with Brave's "Continue where you left off" naming.
    public static let continueWhereLeftOff: StartupPageBehavior = .continueLastSession

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .newTab:
            return "開啟新分頁"
        case .continueLastSession:
            return "繼續瀏覽上次未關閉的分頁"
        case .specificPages:
            return "開啟特定網頁或一組網頁"
        }
    }
}

/// Brave-aligned discrete font size presets mapped to point sizes.
public enum FontSizePreset: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case verySmall
    case small
    case medium
    case large
    case veryLarge

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .verySmall:
            return "極小"
        case .small:
            return "小"
        case .medium:
            return "中"
        case .large:
            return "大"
        case .veryLarge:
            return "極大"
        }
    }

    public var pointSize: Int {
        switch self {
        case .verySmall:
            return 12
        case .small:
            return 14
        case .medium:
            return 16
        case .large:
            return 20
        case .veryLarge:
            return 24
        }
    }

    public static func nearest(forPointSize pt: Int) -> FontSizePreset {
        switch pt {
        case ...12:
            return .verySmall
        case 13...14:
            return .small
        case 15...18:
            return .medium
        case 19...21:
            return .large
        default:
            return .veryLarge
        }
    }
}

/// Display behavior for the sidebar rail in Appearance settings.
public enum SidePanelDisplayBehavior: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case always
    case onHover
    case never

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .always:
            return "總是顯示"
        case .onHover:
            return "滑鼠移入顯示"
        case .never:
            return "永不顯示"
        }
    }
}

/// Horizontal edge placement for the sidebar rail.
public enum SidePanelPosition: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case right
    case left

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .right:
            return "右側"
        case .left:
            return "左側"
        }
    }
}

/// Target destination opened when clicking the optional Home button in the toolbar.
public enum HomeButtonDestination: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case newTab
    case customURL

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .newTab:
            return "新分頁"
        case .customURL:
            return "自訂網址"
        }
    }
}

/// Default webpage font family preference.
public enum DefaultFontFamily: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case system
    case pingFangTC
    case helveticaNeue
    case georgia
    case timesNewRoman
    case sfMono

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system:
            return "系統預設"
        case .pingFangTC:
            return "蘋方-繁 (PingFang TC)"
        case .helveticaNeue:
            return "Helvetica Neue"
        case .georgia:
            return "Georgia"
        case .timesNewRoman:
            return "Times New Roman"
        case .sfMono:
            return "SF Mono"
        }
    }
}

/// Media autoplay policy for embedded audio and video content.
public enum MediaAutoplayPolicy: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case allow
    case blockAudio
    case blockAll

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .allow:
            return "允許"
        case .blockAudio:
            return "僅靜音"
        case .blockAll:
            return "封鎖"
        }
    }
}

/// Default handling behavior for PDF links and documents.
public enum PdfViewingMode: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case openInBrowser
    case download

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openInBrowser:
            return "在瀏覽器內開啟"
        case .download:
            return "直接下載"
        }
    }
}

/// Default site permission policy for location, camera, microphone, notifications, and clipboard.
public enum SitePermissionPolicy: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case ask
    case block

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .ask:
            return "詢問"
        case .block:
            return "封鎖"
        }
    }
}

/// Three-tier HTTPS upgrade policy matching Brave Shields.
public enum HttpsUpgradeLevel: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case disabled
    case standard
    case strict

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .disabled:
            return "停用"
        case .standard:
            return "標準"
        case .strict:
            return "嚴格"
        }
    }

    public var isEnabled: Bool {
        self != .disabled
    }
}

/// Three-tier browser fingerprinting defense level matching Brave Shields.
public enum FingerprintingBlockingLevel: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case disabled
    case standard
    case strict

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .disabled:
            return "停用"
        case .standard:
            return "標準"
        case .strict:
            return "嚴格"
        }
    }

    public var isEnabled: Bool {
        self != .disabled
    }
}

/// Three-tier Safe Browsing protection level matching Brave Privacy & Security settings.
public enum SafeBrowsingLevel: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case none
    case standard
    case enhanced

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .none:
            return "無保護"
        case .standard:
            return "標準保護"
        case .enhanced:
            return "強化保護"
        }
    }

    public var isEnabled: Bool {
        self != .none
    }
}

/// Secure DNS (DNS over HTTPS) provider options matching Brave Privacy & Security settings.
public enum DnsOverHttpsProvider: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case osDefault
    case cloudflare
    case google
    case quad9
    case nextDns

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .osDefault:
            return "使用目前服務商"
        case .cloudflare:
            return "Cloudflare (1.1.1.1)"
        case .google:
            return "Google Public DNS"
        case .quad9:
            return "Quad9"
        case .nextDns:
            return "NextDNS"
        }
    }

    public var endpointURL: String? {
        switch self {
        case .osDefault:
            return nil
        case .cloudflare:
            return "https://cloudflare-dns.com/dns-query"
        case .google:
            return "https://dns.google/dns-query"
        case .quad9:
            return "https://dns.quad9.net/dns-query"
        case .nextDns:
            return "https://dns.nextdns.io/dns-query"
        }
    }
}

/// Full Brave-aligned search engine catalog supporting both normal and private windows,
/// while staying backwards-compatible with `SearchEnginePreference`.
public enum ExtendedSearchEngine: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case google
    case duckDuckGo
    case braveSearch
    case bing
    case yahoo
    case ecosia
    case kagi
    case startpage

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .google:
            return "Google"
        case .duckDuckGo:
            return "DuckDuckGo"
        case .braveSearch:
            return "Brave Search"
        case .bing:
            return "Bing"
        case .yahoo:
            return "Yahoo"
        case .ecosia:
            return "Ecosia"
        case .kagi:
            return "Kagi"
        case .startpage:
            return "Startpage"
        }
    }

    public var urlTemplate: String {
        switch self {
        case .google:
            return "https://www.google.com/search?q=%s"
        case .duckDuckGo:
            return "https://duckduckgo.com/?q=%s"
        case .braveSearch:
            return "https://search.brave.com/search?q=%s"
        case .bing:
            return "https://www.bing.com/search?q=%s"
        case .yahoo:
            return "https://search.yahoo.com/search?p=%s"
        case .ecosia:
            return "https://www.ecosia.org/search?q=%s"
        case .kagi:
            return "https://kagi.com/search?q=%s"
        case .startpage:
            return "https://www.startpage.com/do/search?q=%s"
        }
    }

    public func searchURL(for query: String) -> String {
        var components = URLComponents()
        components.scheme = "https"
        switch self {
        case .google:
            components.host = "www.google.com"
            components.path = "/search"
            components.queryItems = [URLQueryItem(name: "q", value: query)]
        case .duckDuckGo:
            components.host = "duckduckgo.com"
            components.path = "/"
            components.queryItems = [URLQueryItem(name: "q", value: query)]
        case .braveSearch:
            components.host = "search.brave.com"
            components.path = "/search"
            components.queryItems = [URLQueryItem(name: "q", value: query)]
        case .bing:
            components.host = "www.bing.com"
            components.path = "/search"
            components.queryItems = [URLQueryItem(name: "q", value: query)]
        case .yahoo:
            components.host = "search.yahoo.com"
            components.path = "/search"
            components.queryItems = [URLQueryItem(name: "p", value: query)]
        case .ecosia:
            components.host = "www.ecosia.org"
            components.path = "/search"
            components.queryItems = [URLQueryItem(name: "q", value: query)]
        case .kagi:
            components.host = "kagi.com"
            components.path = "/search"
            components.queryItems = [URLQueryItem(name: "q", value: query)]
        case .startpage:
            components.host = "www.startpage.com"
            components.path = "/do/search"
            components.queryItems = [URLQueryItem(name: "q", value: query)]
        }
        return components.url?.absoluteString ?? urlTemplate
    }

    /// Maps to the legacy 3-engine `SearchEnginePreference` when available.
    public var legacyPreference: SearchEnginePreference? {
        switch self {
        case .google:
            return .google
        case .duckDuckGo:
            return .duckDuckGo
        case .bing:
            return .bing
        case .braveSearch, .yahoo, .ecosia, .kagi, .startpage:
            return nil
        }
    }

    public init(legacy: SearchEnginePreference) {
        switch legacy {
        case .google:
            self = .google
        case .duckDuckGo:
            self = .duckDuckGo
        case .bing:
            self = .bing
        }
    }
}

/// Primary browser interface display language options.
/// Selecting an interface language places its BCP-47 code at the front of `preferredLanguages`
/// and broadcasts `BrowserPreferencesBroadcast.didChangeLanguagesNotification`.
public enum InterfaceDisplayLanguage: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case zhTW = "zh-TW"
    case zhCN = "zh-CN"
    case enUS = "en-US"
    case jaJP = "ja-JP"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .zhTW:
            return "繁體中文"
        case .zhCN:
            return "簡體中文"
        case .enUS:
            return "English"
        case .jaJP:
            return "日本語"
        }
    }

    public static func from(languageCode code: String) -> InterfaceDisplayLanguage {
        let lower = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("zh-cn") || lower.hasPrefix("zh-hans") || lower.hasPrefix("zh-sg") {
            return .zhCN
        }
        if lower.hasPrefix("zh") {
            return .zhTW
        }
        if lower.hasPrefix("ja") {
            return .jaJP
        }
        if lower.hasPrefix("en") {
            return .enUS
        }
        return .zhTW
    }
}

/// Text size preset for Live Captions in Accessibility settings.
public enum CaptionTextSize: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case small
    case medium
    case large
    case extraLarge

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .small:
            return "小"
        case .medium:
            return "中"
        case .large:
            return "大"
        case .extraLarge:
            return "極大"
        }
    }
}

/// Errors raised when inspecting or loading an unpacked Chromium `manifest.json` extension directory.
public enum LocalExtensionManifestError: Error, LocalizedError, Sendable, Equatable {
    case directoryNotFound(String)
    case manifestMissing(String)
    case unreadableManifest(String)
    case invalidJSON(String)
    case missingRequiredField(String)
    case unsupportedManifestVersion(Int)

    public var errorDescription: String? {
        switch self {
        case .directoryNotFound(let path):
            return "找不到指定的擴充功能資料夾：\(path)"
        case .manifestMissing(let path):
            return "資料夾內缺少 manifest.json：\(path)"
        case .unreadableManifest(let detail):
            return "無法讀取 manifest.json：\(detail)"
        case .invalidJSON(let detail):
            return "manifest.json 格式無效：\(detail)"
        case .missingRequiredField(let field):
            return "manifest.json 缺少必要欄位「\(field)」。"
        case .unsupportedManifestVersion(let version):
            return "不支援的 manifest_version（\(version)），僅支援 Manifest V2 或 V3。"
        }
    }
}

/// Persisted descriptor for an unpacked local extension loaded from a folder containing `manifest.json`.
public struct LocalExtensionRecord: Identifiable, Sendable, Codable, Equatable {
    public let id: String
    public let name: String
    public let version: String
    public let description: String
    public let directoryPath: String
    public let permissions: [String]
    public var isEnabled: Bool

    public init(
        id: String,
        name: String,
        version: String,
        description: String,
        directoryPath: String,
        permissions: [String],
        isEnabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.description = description
        self.directoryPath = directoryPath
        self.permissions = permissions
        self.isEnabled = isEnabled
    }

    /// Reads and validates `<directoryURL>/manifest.json` via `JSONSerialization`,
    /// requiring non-empty `name`, non-empty `version`, and integer `manifest_version` (2 or 3).
    public static func load(from directoryURL: URL) throws -> LocalExtensionRecord {
        let standardizedDir = directoryURL.standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardizedDir.path, isDirectory: &isDir),
              isDir.boolValue
        else {
            throw LocalExtensionManifestError.directoryNotFound(standardizedDir.path)
        }

        let manifestURL = standardizedDir.appendingPathComponent("manifest.json")
        var manifestIsDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: manifestURL.path, isDirectory: &manifestIsDir),
              !manifestIsDir.boolValue
        else {
            throw LocalExtensionManifestError.manifestMissing(standardizedDir.path)
        }

        let data: Data
        do {
            data = try Data(contentsOf: manifestURL)
        } catch {
            throw LocalExtensionManifestError.unreadableManifest(error.localizedDescription)
        }

        let jsonObject: Any
        do {
            jsonObject = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw LocalExtensionManifestError.invalidJSON(error.localizedDescription)
        }

        guard let manifest = jsonObject as? [String: Any] else {
            throw LocalExtensionManifestError.invalidJSON("根節點必須是 JSON 物件。")
        }

        guard let rawName = manifest["name"] as? String else {
            throw LocalExtensionManifestError.missingRequiredField("name")
        }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw LocalExtensionManifestError.missingRequiredField("name")
        }

        guard let rawVersion = manifest["version"] as? String else {
            throw LocalExtensionManifestError.missingRequiredField("version")
        }
        let version = rawVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !version.isEmpty else {
            throw LocalExtensionManifestError.missingRequiredField("version")
        }

        let manifestVersion: Int
        if let intVal = manifest["manifest_version"] as? Int {
            manifestVersion = intVal
        } else if let numVal = manifest["manifest_version"] as? NSNumber,
                  CFGetTypeID(numVal) != CFBooleanGetTypeID()
        {
            manifestVersion = numVal.intValue
        } else {
            throw LocalExtensionManifestError.missingRequiredField("manifest_version")
        }

        guard manifestVersion == 2 || manifestVersion == 3 else {
            throw LocalExtensionManifestError.unsupportedManifestVersion(manifestVersion)
        }

        let description = (manifest["description"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        var combinedPermissions: [String] = []
        if let perms = manifest["permissions"] as? [String] {
            combinedPermissions.append(contentsOf: perms)
        }
        if let hostPerms = manifest["host_permissions"] as? [String] {
            combinedPermissions.append(contentsOf: hostPerms)
        }

        var deduplicatedPermissions: [String] = []
        var seenPermissions = Set<String>()
        for perm in combinedPermissions {
            let trimmed = perm.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seenPermissions.insert(trimmed).inserted else { continue }
            deduplicatedPermissions.append(trimmed)
        }

        return LocalExtensionRecord(
            id: stableID(forPath: standardizedDir.path),
            name: name,
            version: version,
            description: description,
            directoryPath: standardizedDir.path,
            permissions: deduplicatedPermissions,
            isEnabled: true
        )
    }

    private static func stableID(forPath path: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in path.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return "ext-\(String(hash, radix: 16, uppercase: false))"
    }
}

/// Non-secret metadata for a website password stored exclusively in macOS Keychain.
///
/// Security invariant:
/// Plaintext passwords MUST NEVER be stored in this struct or in `UserDefaults`.
/// The secret itself is stored exclusively in `PrismKeychainStore` under `keychainIdentifier`.
public struct SavedPasswordMetadata: Identifiable, Sendable, Codable, Equatable {
    public let id: String
    public let origin: String
    public let username: String
    public let keychainAccountName: String
    public let updatedAt: Date

    public init(
        id: String,
        origin: String,
        username: String,
        keychainAccountName: String,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.origin = origin
        self.username = username
        self.keychainAccountName = keychainAccountName
        self.updatedAt = updatedAt
    }

    /// Canonical `SecretKeyIdentifier` mapping a saved password ID into macOS Keychain.
    public static func keychainIdentifier(forID id: String) -> SecretKeyIdentifier {
        .customProvider("web-password.\(id)")
    }

    public var keychainIdentifier: SecretKeyIdentifier {
        Self.keychainIdentifier(forID: id)
    }
}

/// Controls whether an enabled third-party password manager extension (such as Bitwarden)
/// replaces the browser's built-in password, payment method, and address autofill engine.
public enum AutofillDefaultProviderMode: String, CaseIterable, Sendable, Codable, Equatable {
    /// Default mode: when Bitwarden or another password manager extension is enabled, it becomes
    /// the browser's default manager for passwords, payment methods, and contact info, suppressing
    /// all competing Chromium native autofill dropdowns.
    case extensionPreferred = "extension_preferred"
    /// Forces the browser's built-in Keychain password and autofill engine to remain in control
    /// even when a third-party password manager extension is installed.
    case browserBuiltIn = "browser_built_in"

    public var displayName: String {
        switch self {
        case .extensionPreferred:
            return "由第三方密碼管理工具（如 Bitwarden）接管為預設"
        case .browserBuiltIn:
            return "使用 Prism 內建自動填入與密碼管理"
        }
    }
}

/// Sub-page navigation state inside Brave-style `設定 -> 自動填入和密碼`.
public enum AutofillSubpage: String, CaseIterable, Sendable, Equatable {
    case overview = "autofill"
    case passwords = "passwords"
    case payments = "payments"
    case contactInfo = "contactInfo"

    public var title: String {
        switch self {
        case .overview:
            return "自動填入和密碼"
        case .passwords:
            return "密碼管理工具"
        case .payments:
            return "付款方式"
        case .contactInfo:
            return "聯絡資訊"
        }
    }

    public var settingsURL: String {
        "prism://settings/\(rawValue)"
    }

    public var pageTitle: String {
        "設定 - \(title)"
    }
}

/// Non-secret metadata for a saved payment method stored in `UserDefaults`.
/// Full card numbers and optional CVC security codes MUST ONLY be stored in macOS Keychain
/// under `keychainIdentifier` / `cvcKeychainIdentifier` (never plaintext JSON or UserDefaults).
public struct SavedPaymentMethodMetadata: Identifiable, Sendable, Codable, Equatable {
    public let id: String
    public var cardholderName: String
    public var brand: String
    public var last4: String
    public var expiryMonth: Int
    public var expiryYear: Int
    public var nickname: String
    public var hasCvcStored: Bool
    public var keychainAccountName: String
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString.lowercased(),
        cardholderName: String,
        brand: String,
        last4: String,
        expiryMonth: Int,
        expiryYear: Int,
        nickname: String = "",
        hasCvcStored: Bool = false,
        keychainAccountName: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.cardholderName = cardholderName
        self.brand = brand
        self.last4 = last4
        self.expiryMonth = expiryMonth
        self.expiryYear = expiryYear
        self.nickname = nickname
        self.hasCvcStored = hasCvcStored
        self.keychainAccountName = keychainAccountName ?? Self.keychainIdentifier(forID: id).accountName
        self.updatedAt = updatedAt
    }

    public static func keychainIdentifier(forID id: String) -> SecretKeyIdentifier {
        .customProvider("payment-card.\(id)")
    }

    public static func cvcKeychainIdentifier(forID id: String) -> SecretKeyIdentifier {
        .customProvider("payment-card-cvc.\(id)")
    }

    public var keychainIdentifier: SecretKeyIdentifier {
        Self.keychainIdentifier(forID: id)
    }

    public var cvcKeychainIdentifier: SecretKeyIdentifier {
        Self.cvcKeychainIdentifier(forID: id)
    }

    /// Infers standard payment network brand from card digits without storing the raw PAN.
    public static func inferCardBrand(fromDigits digits: String) -> String {
        if digits.hasPrefix("4") {
            return "Visa"
        }
        if digits.hasPrefix("34") || digits.hasPrefix("37") {
            return "American Express"
        }
        if digits.hasPrefix("35") {
            return "JCB"
        }
        if digits.hasPrefix("51") || digits.hasPrefix("52") || digits.hasPrefix("53")
            || digits.hasPrefix("54") || digits.hasPrefix("55")
            || digits.hasPrefix("22") || digits.hasPrefix("23") || digits.hasPrefix("24")
            || digits.hasPrefix("25") || digits.hasPrefix("26") || digits.hasPrefix("27")
        {
            return "Mastercard"
        }
        if digits.hasPrefix("62") {
            return "UnionPay"
        }
        return "信用卡"
    }

    public var formattedExpiry: String {
        String(format: "%02d/%02d", max(1, min(12, expiryMonth)), expiryYear % 100)
    }
}

/// Persisted autofill address entry (non-secret contact details).
public struct SavedAddressRecord: Identifiable, Sendable, Codable, Equatable {
    public let id: String
    public var fullName: String
    public var street: String
    public var city: String
    public var postalCode: String
    public var phone: String
    public var email: String

    public init(
        id: String = UUID().uuidString.lowercased(),
        fullName: String,
        street: String,
        city: String,
        postalCode: String,
        phone: String,
        email: String
    ) {
        self.id = id
        self.fullName = fullName
        self.street = street
        self.city = city
        self.postalCode = postalCode
        self.phone = phone
        self.email = email
    }
}

/// User selection controlling which local browsing artifacts to clear and for what lookback window.
public struct ClearBrowsingDataOptions: Sendable, Equatable {
    public var clearHistory: Bool
    public var clearCookies: Bool
    public var clearCache: Bool
    public var clearDownloadHistory: Bool
    /// `nil` means all time; supported presets: `1` (1h), `24` (24h), `168` (7d), `672` (4w), `nil` (all time).
    public var timeRangeHours: Int?

    public init(
        clearHistory: Bool = true,
        clearCookies: Bool = true,
        clearCache: Bool = true,
        clearDownloadHistory: Bool = false,
        timeRangeHours: Int? = nil
    ) {
        self.clearHistory = clearHistory
        self.clearCookies = clearCookies
        self.clearCache = clearCache
        self.clearDownloadHistory = clearDownloadHistory
        self.timeRangeHours = timeRangeHours
    }

    public static let timeRangePresets: [(title: String, hours: Int?)] = [
        ("過去 1 小時", 1),
        ("過去 24 小時", 24),
        ("過去 7 天", 168),
        ("過去 4 週", 672),
        ("不限時間", nil),
    ]

    public var timeRangeDisplayName: String {
        Self.displayName(forTimeRangeHours: timeRangeHours)
    }

    public static func displayName(forTimeRangeHours hours: Int?) -> String {
        switch hours {
        case nil:
            return "不限時間"
        case 1:
            return "過去 1 小時"
        case 24:
            return "過去 24 小時"
        case 168:
            return "過去 7 天"
        case 672:
            return "過去 4 週"
        case 720:
            return "過去 30 天"
        case let custom?:
            return "過去 \(custom) 小時"
        }
    }
}

/// Result report produced after performing a clear-browsing-data action.
public struct ClearBrowsingDataOutcome: Sendable, Equatable {
    public let clearedHistoryCount: Int
    public let clearedCookies: Bool
    public let clearedCache: Bool
    public let clearedDownloadHistory: Bool

    public init(
        clearedHistoryCount: Int,
        clearedCookies: Bool,
        clearedCache: Bool,
        clearedDownloadHistory: Bool = false
    ) {
        self.clearedHistoryCount = clearedHistoryCount
        self.clearedCookies = clearedCookies
        self.clearedCache = clearedCache
        self.clearedDownloadHistory = clearedDownloadHistory
    }
}

/// Curated profile accent color swatch for the Get Started profile card.
public struct ProfileAccentSwatch: Identifiable, Sendable, Equatable {
    public let hex: UInt32
    public let name: String

    public var id: UInt32 { hex }

    public init(hex: UInt32, name: String) {
        self.hex = hex
        self.name = name
    }

    public static let allSwatches: [ProfileAccentSwatch] = [
        ProfileAccentSwatch(hex: 0x95A2FF, name: "紫藍色"),
        ProfileAccentSwatch(hex: 0xFF5522, name: "橘紅色"),
        ProfileAccentSwatch(hex: 0x2FBF71, name: "翡翠綠"),
        ProfileAccentSwatch(hex: 0x3B82F6, name: "藍色"),
        ProfileAccentSwatch(hex: 0xF59E0B, name: "琥珀色"),
        ProfileAccentSwatch(hex: 0xEC4899, name: "粉紅色"),
    ]
}

/// Supported language catalog entry for `Accept-Language` ordering in Settings -> 語言.
public struct BrowserLanguageOption: Identifiable, Sendable, Equatable {
    public let code: String
    public let localizedName: String
    public let nativeName: String

    public var id: String { code }

    public init(code: String, localizedName: String, nativeName: String) {
        self.code = code
        self.localizedName = localizedName
        self.nativeName = nativeName
    }

    public static let catalog: [BrowserLanguageOption] = [
        BrowserLanguageOption(code: "zh-TW", localizedName: "中文（台灣）", nativeName: "繁體中文（台灣）"),
        BrowserLanguageOption(code: "zh-Hant", localizedName: "中文（繁體）", nativeName: "繁體中文"),
        BrowserLanguageOption(code: "zh-CN", localizedName: "中文（簡體）", nativeName: "简体中文"),
        BrowserLanguageOption(code: "en-US", localizedName: "英文（美國）", nativeName: "English (United States)"),
        BrowserLanguageOption(code: "en", localizedName: "英文", nativeName: "English"),
        BrowserLanguageOption(code: "ja-JP", localizedName: "日文（日本）", nativeName: "日本語"),
        BrowserLanguageOption(code: "ja", localizedName: "日文", nativeName: "日本語"),
        BrowserLanguageOption(code: "ko", localizedName: "韓文", nativeName: "한국어"),
        BrowserLanguageOption(code: "zh-HK", localizedName: "中文（香港）", nativeName: "繁體中文（香港）"),
        BrowserLanguageOption(code: "en-GB", localizedName: "英文（英國）", nativeName: "English (United Kingdom)"),
        BrowserLanguageOption(code: "fr", localizedName: "法文", nativeName: "Français"),
        BrowserLanguageOption(code: "de", localizedName: "德文", nativeName: "Deutsch"),
        BrowserLanguageOption(code: "es", localizedName: "西班牙文", nativeName: "Español"),
    ]

    public static func displayName(for code: String) -> String {
        if let known = catalog.first(where: { $0.code.caseInsensitiveCompare(code) == .orderedSame }) {
            return "\(known.localizedName) — \(known.nativeName)"
        }
        return code
    }
}

// MARK: - Cross-Window Preferences Broadcast

/// Cross-window `NotificationCenter` broadcast channel for extended browser preferences.
public enum BrowserPreferencesBroadcast {
    public static let didChangeStartupBehaviorNotification = Notification.Name(
        "com.projectprism.browser.startupBehaviorDidChange"
    )
    public static let didChangeThemeModeNotification = Notification.Name(
        "com.projectprism.browser.themeModeDidChange"
    )
    public static let didChangeSidePanelPreferencesNotification = Notification.Name(
        "com.projectprism.browser.sidePanelPreferencesDidChange"
    )
    public static let didChangeHomeButtonDestinationNotification = Notification.Name(
        "com.projectprism.browser.homeButtonDestinationDidChange"
    )
    public static let didChangeShowAllBookmarksButtonNotification = Notification.Name(
        "com.projectprism.browser.showAllBookmarksButtonDidChange"
    )
    public static let didChangeToolbarButtonsVisibilityNotification = Notification.Name(
        "com.projectprism.browser.toolbarButtonsVisibilityDidChange"
    )
    public static let didChangeVerticalTabsNotification = Notification.Name(
        "com.projectprism.browser.verticalTabsDidChange"
    )
    public static let didChangeContentPreferencesNotification = Notification.Name(
        "com.projectprism.browser.contentPreferencesDidChange"
    )
    public static let didChangeSitePermissionsNotification = Notification.Name(
        "com.projectprism.browser.sitePermissionsDidChange"
    )
    public static let didChangeShieldsPreferencesNotification = Notification.Name(
        "com.projectprism.browser.shieldsPreferencesDidChange"
    )
    public static let didChangePrivacyPreferencesNotification = Notification.Name(
        "com.projectprism.browser.privacyPreferencesDidChange"
    )
    public static let didChangeSearchEnginesNotification = Notification.Name(
        "com.projectprism.browser.searchEnginesDidChange"
    )
    public static let didChangeDownloadPreferencesNotification = Notification.Name(
        "com.projectprism.browser.downloadPreferencesDidChange"
    )
    public static let didChangeLanguagesNotification = Notification.Name(
        "com.projectprism.browser.preferredLanguagesDidChange"
    )
    public static let didChangeDefaultZoomNotification = Notification.Name(
        "com.projectprism.browser.defaultZoomDidChange"
    )
    public static let didChangeAccessibilityPreferencesNotification = Notification.Name(
        "com.projectprism.browser.accessibilityPreferencesDidChange"
    )
    public static let didChangeSystemPreferencesNotification = Notification.Name(
        "com.projectprism.browser.systemPreferencesDidChange"
    )
    public static let didRequestClearBrowsingDataNotification = Notification.Name(
        "com.projectprism.browser.clearBrowsingDataRequested"
    )

    public static let startupBehaviorUserInfoKey = "startupBehavior"
    public static let startupSpecificURLsUserInfoKey = "startupSpecificURLs"
    public static let themeModeUserInfoKey = "themeMode"
    public static let sidePanelDisplayBehaviorUserInfoKey = "sidePanelDisplayBehavior"
    public static let sidePanelPositionUserInfoKey = "sidePanelPosition"
    public static let homeButtonDestinationUserInfoKey = "homeButtonDestination"
    public static let homeButtonCustomURLUserInfoKey = "homeButtonCustomURL"
    public static let showAllBookmarksButtonUserInfoKey = "showAllBookmarksButton"
    public static let showAiToolboxButtonUserInfoKey = "showAiToolboxButton"
    public static let showWorkflowRecorderButtonUserInfoKey = "showWorkflowRecorderButton"
    public static let useVerticalTabsUserInfoKey = "useVerticalTabs"
    public static let newTabUseAuroraBackgroundUserInfoKey = "newTabUseAuroraBackground"
    public static let newTabShowStatsCardUserInfoKey = "newTabShowStatsCard"
    public static let newTabShowQuickAccessCardUserInfoKey = "newTabShowQuickAccessCard"
    public static let defaultFontFamilyUserInfoKey = "defaultFontFamily"
    public static let mediaAutoplayPolicyUserInfoKey = "mediaAutoplayPolicy"
    public static let pdfViewingModeUserInfoKey = "pdfViewingMode"
    public static let youtubeLive4xGuardEnabledUserInfoKey = "youtubeLive4xGuardEnabled"
    public static let autoReaderModeEnabledUserInfoKey = "autoReaderModeEnabled"
    public static let locationPermissionUserInfoKey = "locationPermission"
    public static let cameraPermissionUserInfoKey = "cameraPermission"
    public static let microphonePermissionUserInfoKey = "microphonePermission"
    public static let notificationsPermissionUserInfoKey = "notificationsPermission"
    public static let clipboardPermissionUserInfoKey = "clipboardPermission"
    public static let httpsUpgradeLevelUserInfoKey = "httpsUpgradeLevel"
    public static let fingerprintingBlockingLevelUserInfoKey = "fingerprintingBlockingLevel"
    public static let cookieBlockingLevelUserInfoKey = "cookieBlockingLevel"
    public static let blockScriptsByDefaultUserInfoKey = "blockScriptsByDefault"
    public static let blockSocialEmbedsUserInfoKey = "blockSocialEmbeds"
    public static let safeBrowsingLevelUserInfoKey = "safeBrowsingLevel"
    public static let dnsOverHttpsProviderUserInfoKey = "dnsOverHttpsProvider"
    public static let dnsOverHttpsEndpointUserInfoKey = "dnsOverHttpsEndpoint"
    public static let sendDoNotTrackHeaderUserInfoKey = "sendDoNotTrackHeader"
    public static let defaultExtendedSearchEngineUserInfoKey = "defaultExtendedSearchEngine"
    public static let privateExtendedSearchEngineUserInfoKey = "privateExtendedSearchEngine"
    public static let defaultSearchEngineURLTemplateUserInfoKey = "defaultSearchEngineURLTemplate"
    public static let privateSearchEngineURLTemplateUserInfoKey = "privateSearchEngineURLTemplate"
    public static let downloadDirectoryPathUserInfoKey = "downloadDirectoryPath"
    public static let askWhereToSaveBeforeDownloadUserInfoKey = "askWhereToSaveBeforeDownload"
    public static let interfaceDisplayLanguageUserInfoKey = "interfaceDisplayLanguage"
    public static let acceptLanguageCSVUserInfoKey = "acceptLanguageCSV"
    public static let preferredLanguagesUserInfoKey = "preferredLanguages"
    public static let spellCheckEnabledUserInfoKey = "spellCheckEnabled"
    public static let offerPageTranslationUserInfoKey = "offerPageTranslation"
    public static let defaultPageZoomPercentUserInfoKey = "defaultPageZoomPercent"
    public static let defaultFontSizePtUserInfoKey = "defaultFontSizePt"
    public static let fontSizePresetUserInfoKey = "fontSizePreset"
    public static let highContrastEnabledUserInfoKey = "highContrastEnabled"
    public static let highlightKeyboardFocusUserInfoKey = "highlightKeyboardFocus"
    public static let respectReduceMotionUserInfoKey = "respectReduceMotion"
    public static let caretBrowsingEnabledUserInfoKey = "caretBrowsingEnabled"
    public static let liveCaptionsEnabledUserInfoKey = "liveCaptionsEnabled"
    public static let captionTextSizeUserInfoKey = "captionTextSize"
    public static let minimumFontSizePtUserInfoKey = "minimumFontSizePt"
    public static let hardwareAccelerationEnabledUserInfoKey = "hardwareAccelerationEnabled"
    public static let continueRunningInBackgroundUserInfoKey = "continueRunningInBackground"
    public static let clearHistoryUserInfoKey = "clearHistory"
    public static let clearCookiesUserInfoKey = "clearCookies"
    public static let clearCacheUserInfoKey = "clearCache"
    public static let clearDownloadHistoryUserInfoKey = "clearDownloadHistory"
    public static let timeRangeHoursUserInfoKey = "timeRangeHours"

    public static func postStartupBehaviorChanged(
        behavior: StartupPageBehavior,
        specificURLs: [String],
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeStartupBehaviorNotification,
            object: nil,
            userInfo: [
                startupBehaviorUserInfoKey: behavior.rawValue,
                startupSpecificURLsUserInfoKey: specificURLs,
            ]
        )
    }

    public static func postThemeModeChanged(
        _ mode: BrowserThemeMode,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeThemeModeNotification,
            object: nil,
            userInfo: [themeModeUserInfoKey: mode.rawValue]
        )
    }

    public static func postShowAllBookmarksButtonChanged(
        _ visible: Bool,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeShowAllBookmarksButtonNotification,
            object: nil,
            userInfo: [showAllBookmarksButtonUserInfoKey: visible]
        )
    }

    public static func postToolbarButtonsVisibilityChanged(
        showAiToolboxButton: Bool,
        showWorkflowRecorderButton: Bool,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeToolbarButtonsVisibilityNotification,
            object: nil,
            userInfo: [
                showAiToolboxButtonUserInfoKey: showAiToolboxButton,
                showWorkflowRecorderButtonUserInfoKey: showWorkflowRecorderButton,
            ]
        )
    }

    public static func postVerticalTabsChanged(
        _ enabled: Bool,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeVerticalTabsNotification,
            object: nil,
            userInfo: [useVerticalTabsUserInfoKey: enabled]
        )
    }

    public static func postSidePanelPreferencesChanged(
        displayBehavior: SidePanelDisplayBehavior,
        position: SidePanelPosition,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeSidePanelPreferencesNotification,
            object: nil,
            userInfo: [
                sidePanelDisplayBehaviorUserInfoKey: displayBehavior.rawValue,
                sidePanelPositionUserInfoKey: position.rawValue,
            ]
        )
    }

    public static func postHomeButtonDestinationChanged(
        destination: HomeButtonDestination,
        customURL: String,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeHomeButtonDestinationNotification,
            object: nil,
            userInfo: [
                homeButtonDestinationUserInfoKey: destination.rawValue,
                homeButtonCustomURLUserInfoKey: customURL,
            ]
        )
    }

    public static func postContentPreferencesChanged(
        newTabUseAuroraBackground: Bool,
        newTabShowStatsCard: Bool,
        newTabShowQuickAccessCard: Bool,
        mediaAutoplayPolicy: MediaAutoplayPolicy,
        youtubeLive4xGuardEnabled: Bool,
        autoReaderModeEnabled: Bool,
        defaultFontFamily: DefaultFontFamily = .system,
        pdfViewingMode: PdfViewingMode = .openInBrowser,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeContentPreferencesNotification,
            object: nil,
            userInfo: [
                newTabUseAuroraBackgroundUserInfoKey: newTabUseAuroraBackground,
                newTabShowStatsCardUserInfoKey: newTabShowStatsCard,
                newTabShowQuickAccessCardUserInfoKey: newTabShowQuickAccessCard,
                defaultFontFamilyUserInfoKey: defaultFontFamily.rawValue,
                mediaAutoplayPolicyUserInfoKey: mediaAutoplayPolicy.rawValue,
                pdfViewingModeUserInfoKey: pdfViewingMode.rawValue,
                youtubeLive4xGuardEnabledUserInfoKey: youtubeLive4xGuardEnabled,
                autoReaderModeEnabledUserInfoKey: autoReaderModeEnabled,
            ]
        )
    }

    public static func postSitePermissionsChanged(
        location: SitePermissionPolicy,
        camera: SitePermissionPolicy,
        microphone: SitePermissionPolicy,
        notifications: SitePermissionPolicy,
        clipboard: SitePermissionPolicy,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeSitePermissionsNotification,
            object: nil,
            userInfo: [
                locationPermissionUserInfoKey: location.rawValue,
                cameraPermissionUserInfoKey: camera.rawValue,
                microphonePermissionUserInfoKey: microphone.rawValue,
                notificationsPermissionUserInfoKey: notifications.rawValue,
                clipboardPermissionUserInfoKey: clipboard.rawValue,
            ]
        )
    }

    public static func postShieldsPreferencesChanged(
        httpsUpgradeLevel: HttpsUpgradeLevel,
        fingerprintingBlockingLevel: FingerprintingBlockingLevel,
        cookieBlockingLevel: String,
        blockScriptsByDefault: Bool,
        blockSocialEmbeds: Bool,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeShieldsPreferencesNotification,
            object: nil,
            userInfo: [
                httpsUpgradeLevelUserInfoKey: httpsUpgradeLevel.rawValue,
                fingerprintingBlockingLevelUserInfoKey: fingerprintingBlockingLevel.rawValue,
                cookieBlockingLevelUserInfoKey: cookieBlockingLevel,
                blockScriptsByDefaultUserInfoKey: blockScriptsByDefault,
                blockSocialEmbedsUserInfoKey: blockSocialEmbeds,
            ]
        )
    }

    public static func postPrivacyPreferencesChanged(
        safeBrowsingLevel: SafeBrowsingLevel,
        dnsOverHttpsProvider: DnsOverHttpsProvider,
        sendDoNotTrackHeader: Bool,
        center: NotificationCenter = .default
    ) {
        var info: [String: Any] = [
            safeBrowsingLevelUserInfoKey: safeBrowsingLevel.rawValue,
            dnsOverHttpsProviderUserInfoKey: dnsOverHttpsProvider.rawValue,
            sendDoNotTrackHeaderUserInfoKey: sendDoNotTrackHeader,
        ]
        if let endpoint = dnsOverHttpsProvider.endpointURL {
            info[dnsOverHttpsEndpointUserInfoKey] = endpoint
        }
        center.post(
            name: didChangePrivacyPreferencesNotification,
            object: nil,
            userInfo: info
        )
    }

    public static func postSearchEnginesChanged(
        defaultEngine: ExtendedSearchEngine,
        privateEngine: ExtendedSearchEngine,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeSearchEnginesNotification,
            object: nil,
            userInfo: [
                defaultExtendedSearchEngineUserInfoKey: defaultEngine.rawValue,
                privateExtendedSearchEngineUserInfoKey: privateEngine.rawValue,
                defaultSearchEngineURLTemplateUserInfoKey: defaultEngine.urlTemplate,
                privateSearchEngineURLTemplateUserInfoKey: privateEngine.urlTemplate,
            ]
        )
    }

    public static func postDownloadPreferencesChanged(
        directoryPath: String,
        askWhereToSaveBeforeDownload: Bool,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeDownloadPreferencesNotification,
            object: nil,
            userInfo: [
                downloadDirectoryPathUserInfoKey: directoryPath,
                askWhereToSaveBeforeDownloadUserInfoKey: askWhereToSaveBeforeDownload,
            ]
        )
    }

    public static func postLanguagesChanged(
        preferredLanguages: [String],
        spellCheckEnabled: Bool,
        interfaceDisplayLanguage: InterfaceDisplayLanguage? = nil,
        offerPageTranslation: Bool = true,
        center: NotificationCenter = .default
    ) {
        let csv = preferredLanguages.joined(separator: ",")
        let resolvedInterface = interfaceDisplayLanguage
            ?? InterfaceDisplayLanguage.from(languageCode: preferredLanguages.first ?? "zh-TW")
        center.post(
            name: didChangeLanguagesNotification,
            object: nil,
            userInfo: [
                interfaceDisplayLanguageUserInfoKey: resolvedInterface.rawValue,
                acceptLanguageCSVUserInfoKey: csv,
                preferredLanguagesUserInfoKey: preferredLanguages,
                spellCheckEnabledUserInfoKey: spellCheckEnabled,
                offerPageTranslationUserInfoKey: offerPageTranslation,
            ]
        )
    }

    public static func postDefaultZoomChanged(
        zoomPercent: Int,
        fontSizePt: Int,
        fontSizePreset: FontSizePreset? = nil,
        center: NotificationCenter = .default
    ) {
        let preset = fontSizePreset ?? FontSizePreset.nearest(forPointSize: fontSizePt)
        center.post(
            name: didChangeDefaultZoomNotification,
            object: nil,
            userInfo: [
                defaultPageZoomPercentUserInfoKey: zoomPercent,
                defaultFontSizePtUserInfoKey: fontSizePt,
                fontSizePresetUserInfoKey: preset.rawValue,
            ]
        )
    }

    public static func postAccessibilityPreferencesChanged(
        highlightKeyboardFocus: Bool,
        respectReduceMotion: Bool,
        caretBrowsingEnabled: Bool,
        minimumFontSizePt: Int,
        highContrastEnabled: Bool = false,
        liveCaptionsEnabled: Bool = false,
        captionTextSize: CaptionTextSize = .medium,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeAccessibilityPreferencesNotification,
            object: nil,
            userInfo: [
                highContrastEnabledUserInfoKey: highContrastEnabled,
                highlightKeyboardFocusUserInfoKey: highlightKeyboardFocus,
                respectReduceMotionUserInfoKey: respectReduceMotion,
                caretBrowsingEnabledUserInfoKey: caretBrowsingEnabled,
                liveCaptionsEnabledUserInfoKey: liveCaptionsEnabled,
                captionTextSizeUserInfoKey: captionTextSize.rawValue,
                minimumFontSizePtUserInfoKey: minimumFontSizePt,
            ]
        )
    }

    public static func postSystemPreferencesChanged(
        hardwareAccelerationEnabled: Bool,
        continueRunningInBackground: Bool,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeSystemPreferencesNotification,
            object: nil,
            userInfo: [
                hardwareAccelerationEnabledUserInfoKey: hardwareAccelerationEnabled,
                continueRunningInBackgroundUserInfoKey: continueRunningInBackground,
            ]
        )
    }

    public static func postClearBrowsingDataRequested(
        _ options: ClearBrowsingDataOptions,
        center: NotificationCenter = .default
    ) {
        var info: [String: Any] = [
            clearHistoryUserInfoKey: options.clearHistory,
            clearCookiesUserInfoKey: options.clearCookies,
            clearCacheUserInfoKey: options.clearCache,
            clearDownloadHistoryUserInfoKey: options.clearDownloadHistory,
        ]
        if let hours = options.timeRangeHours {
            info[timeRangeHoursUserInfoKey] = hours
        }
        center.post(
            name: didRequestClearBrowsingDataNotification,
            object: nil,
            userInfo: info
        )
    }
}

// MARK: - UserDefaults Persistence Store (Injectable for `:memory:` / Tests)

/// Real `UserDefaults`-backed persistence helper for non-secret browser preferences.
///
/// Pass `userDefaults: nil` for `:memory:` or test isolation so `UserDefaults.standard` is never polluted.
/// Secrets (API keys, OAuth tokens, saved website passwords) are strictly prohibited from this store
/// and MUST remain exclusively in `PrismKeychainStore`.
public struct BrowserPreferencesStore {
    /// Shared standard-backed preferences store convenience accessor for cross-module readers.
    public static var shared: BrowserPreferencesStore {
        BrowserPreferencesStore(userDefaults: .standard)
    }

    public static let defaultProfileDisplayName = "個人"
    public static let defaultProfileAccentColorHex: UInt32 = 0x95A2FF
    public static let defaultPageZoomPercent = 100
    public static let supportedZoomPercents: [Int] = [
        25, 33, 50, 67, 75, 80, 90, 100, 110, 125, 150, 175, 200, 250, 300, 400, 500,
    ]
    public static let defaultFontSizePt = 16
    public static let supportedFontSizesPt: [Int] = [12, 14, 16, 18, 20, 24]
    public static let defaultMinimumFontSizePt = 12
    public static let supportedMinimumFontSizesPt: [Int] = [10, 12, 14, 16, 18, 20]
    public static let defaultPreferredLanguages: [String] = ["zh-TW", "zh-Hant", "en-US", "en"]

    public static var defaultDownloadDirectoryPath: String {
        if let downloadsURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            return downloadsURL.path
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Downloads", isDirectory: true)
            .path
    }

    public enum Keys {
        // Get Started
        public static let profileDisplayName = "com.projectprism.browser.profileDisplayName"
        public static let profileAccentColorHex = "com.projectprism.browser.profileAccentColorHex"
        public static let startupBehavior = "com.projectprism.browser.startupBehavior"
        public static let startupSpecificURLs = "com.projectprism.browser.startupSpecificURLs"

        // Appearance
        public static let themeMode = "com.projectprism.browser.themeMode"
        public static let defaultPageZoomPercent = "com.projectprism.browser.defaultPageZoomPercent"
        public static let defaultFontSizePt = "com.projectprism.browser.defaultFontSizePt"
        public static let fontSizePreset = "com.projectprism.browser.fontSizePreset"
        public static let sidePanelDisplayBehavior = "com.projectprism.browser.sidePanelDisplayBehavior"
        public static let sidePanelPosition = "com.projectprism.browser.sidePanelPosition"
        public static let homeButtonDestination = "com.projectprism.browser.homeButtonDestination"
        public static let homeButtonCustomURL = "com.projectprism.browser.homeButtonCustomURL"
        public static let showAllBookmarksButton = "com.projectprism.browser.showAllBookmarksButton"
        public static let showAiToolboxButton = "com.projectprism.browser.showAiToolboxButton"
        public static let showWorkflowRecorderButton = "com.projectprism.browser.showWorkflowRecorderButton"
        public static let useVerticalTabs = "com.projectprism.browser.useVerticalTabs"

        // Content
        public static let newTabUseAuroraBackground = "com.projectprism.browser.newTabUseAuroraBackground"
        public static let newTabShowStatsCard = "com.projectprism.browser.newTabShowStatsCard"
        public static let newTabShowQuickAccessCard = "com.projectprism.browser.newTabShowQuickAccessCard"
        public static let defaultFontFamily = "com.projectprism.browser.defaultFontFamily"
        public static let mediaAutoplayPolicy = "com.projectprism.browser.mediaAutoplayPolicy"
        public static let pdfViewingMode = "com.projectprism.browser.pdfViewingMode"
        public static let youtubeLive4xGuardEnabled = "com.projectprism.browser.youtubeLive4xGuardEnabled"
        public static let autoReaderModeEnabled = "com.projectprism.browser.autoReaderModeEnabled"
        public static let sitePermissionLocation = "com.projectprism.browser.permissions.location"
        public static let sitePermissionCamera = "com.projectprism.browser.permissions.camera"
        public static let sitePermissionMicrophone = "com.projectprism.browser.permissions.microphone"
        public static let sitePermissionNotifications = "com.projectprism.browser.permissions.notifications"
        public static let sitePermissionClipboard = "com.projectprism.browser.permissions.clipboard"

        // Shields (Extended)
        public static let httpsUpgradeLevel = "com.projectprism.browser.httpsUpgradeLevel"
        public static let fingerprintingBlockingLevel = "com.projectprism.browser.fingerprintingBlockingLevel"
        public static let blockScriptsByDefault = "com.projectprism.browser.blockScriptsByDefault"
        public static let blockSocialEmbeds = "com.projectprism.browser.blockSocialEmbeds"

        // Privacy & Security (Extended)
        public static let sendDoNotTrackHeader = "com.projectprism.browser.sendDoNotTrackHeader"
        public static let safeBrowsingProtectionEnabled = "com.projectprism.browser.safeBrowsingProtectionEnabled"
        public static let safeBrowsingLevel = "com.projectprism.browser.safeBrowsingLevel"
        public static let dnsOverHttpsProvider = "com.projectprism.browser.dnsOverHttpsProvider"

        // Search Engine (Normal + Private Window)
        public static let privateWindowSearchEngine = "com.projectprism.browser.privateWindowSearchEngine"
        public static let defaultExtendedSearchEngine = "com.projectprism.browser.defaultExtendedSearchEngine"
        public static let privateExtendedSearchEngine = "com.projectprism.browser.privateExtendedSearchEngine"

        // Extensions
        public static let developerModeEnabled = "com.projectprism.browser.extensions.developerModeEnabled"
        public static let loadedExtensions = "com.projectprism.browser.extensions.loadedRecords"
        public static let builtInPdfViewerEnabled = "com.projectprism.browser.extensions.builtInPdfViewerEnabled"
        public static let mediaRouterEnabled = "com.projectprism.browser.extensions.mediaRouterEnabled"

        // Autofill & Passwords (Metadata ONLY — Zero Plaintext Passwords or Card Numbers)
        public static let defaultAutofillProviderMode = "com.projectprism.browser.autofill.defaultProviderMode"
        public static let offerToSavePasswords = "com.projectprism.browser.autofill.offerToSavePasswords"
        public static let autoSignInEnabled = "com.projectprism.browser.autofill.autoSignInEnabled"
        public static let savedPasswordMetadata = "com.projectprism.browser.autofill.savedPasswordMetadata"
        public static let savedAddresses = "com.projectprism.browser.autofill.savedAddresses"
        public static let savedPaymentMethodMetadata = "com.projectprism.browser.autofill.savedPaymentMethodMetadata"
        public static let paymentAutofillEnabled = "com.projectprism.browser.autofill.paymentAutofillEnabled"
        public static let requireAuthBeforePaymentAutofill = "com.projectprism.browser.autofill.requireAuthBeforePaymentAutofill"
        public static let savePaymentSecurityCodes = "com.projectprism.browser.autofill.savePaymentSecurityCodes"
        public static let allowSitesToCheckPaymentMethods = "com.projectprism.browser.autofill.allowSitesToCheckPaymentMethods"
        public static let allowAutofillInIncognito = "com.projectprism.browser.autofill.allowInIncognito"

        // Languages
        public static let interfaceDisplayLanguage = "com.projectprism.browser.languages.interfaceDisplayLanguage"
        public static let preferredLanguages = "com.projectprism.browser.languages.preferred"
        public static let spellCheckEnabled = "com.projectprism.browser.languages.spellCheckEnabled"
        public static let offerPageTranslation = "com.projectprism.browser.languages.offerPageTranslation"

        // Downloads
        public static let downloadDirectoryPath = "com.projectprism.browser.downloads.directoryPath"
        public static let askWhereToSaveBeforeDownload = "com.projectprism.browser.downloads.askWhereToSave"

        // Accessibility
        public static let highContrastEnabled = "com.projectprism.browser.accessibility.highContrastEnabled"
        public static let highlightKeyboardFocus = "com.projectprism.browser.accessibility.highlightKeyboardFocus"
        public static let respectReduceMotion = "com.projectprism.browser.accessibility.respectReduceMotion"
        public static let caretBrowsingEnabled = "com.projectprism.browser.accessibility.caretBrowsingEnabled"
        public static let liveCaptionsEnabled = "com.projectprism.browser.accessibility.liveCaptionsEnabled"
        public static let captionTextSize = "com.projectprism.browser.accessibility.captionTextSize"
        public static let minimumFontSizePt = "com.projectprism.browser.accessibility.minimumFontSizePt"

        // System
        public static let hardwareAccelerationEnabled = "com.projectprism.browser.system.hardwareAccelerationEnabled"
        public static let continueRunningInBackground = "com.projectprism.browser.system.continueRunningInBackground"
    }

    public let userDefaults: UserDefaults?

    public init(userDefaults: UserDefaults? = .standard) {
        self.userDefaults = userDefaults
    }

    /// Convenience property reading ordered preferred BCP-47 languages (first entry mirrors interface language).
    public var preferredLanguages: [String] {
        loadPreferredLanguages()
    }

    /// Convenience property reading the active interface display language.
    public var interfaceDisplayLanguage: InterfaceDisplayLanguage {
        loadInterfaceDisplayLanguage()
    }

    // MARK: - Typed Loaders & Savers

    public func loadBool(forKey key: String, default defaultValue: Bool) -> Bool {
        guard let userDefaults, userDefaults.object(forKey: key) != nil else {
            return defaultValue
        }
        return userDefaults.bool(forKey: key)
    }

    public func saveBool(_ value: Bool, forKey key: String) {
        userDefaults?.set(value, forKey: key)
    }

    public func loadInt(forKey key: String, default defaultValue: Int) -> Int {
        guard let userDefaults, userDefaults.object(forKey: key) != nil else {
            return defaultValue
        }
        return userDefaults.integer(forKey: key)
    }

    public func saveInt(_ value: Int, forKey key: String) {
        userDefaults?.set(value, forKey: key)
    }

    public func loadUInt32(forKey key: String, default defaultValue: UInt32) -> UInt32 {
        guard let userDefaults, let number = userDefaults.object(forKey: key) as? NSNumber else {
            return defaultValue
        }
        return number.uint32Value
    }

    public func saveUInt32(_ value: UInt32, forKey key: String) {
        userDefaults?.set(NSNumber(value: value), forKey: key)
    }

    public func loadString(forKey key: String, default defaultValue: String) -> String {
        guard let raw = userDefaults?.string(forKey: key), !raw.isEmpty else {
            return defaultValue
        }
        return raw
    }

    public func saveString(_ value: String, forKey key: String) {
        userDefaults?.set(value, forKey: key)
    }

    public func loadStringArray(forKey key: String, default defaultValue: [String]) -> [String] {
        guard let array = userDefaults?.stringArray(forKey: key) else {
            return defaultValue
        }
        return array
    }

    public func saveStringArray(_ value: [String], forKey key: String) {
        userDefaults?.set(value, forKey: key)
    }

    public func loadCodable<T: Decodable>(_ type: T.Type, forKey key: String, default defaultValue: T) -> T {
        guard let data = userDefaults?.data(forKey: key) else {
            return defaultValue
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(T.self, from: data)) ?? defaultValue
    }

    public func saveCodable<T: Encodable>(_ value: T, forKey key: String) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(value) {
            userDefaults?.set(data, forKey: key)
        }
    }

    // MARK: - Domain Convenience Methods

    public func loadThemeMode() -> BrowserThemeMode {
        guard let raw = userDefaults?.string(forKey: Keys.themeMode),
              let parsed = BrowserThemeMode(rawValue: raw)
        else {
            return .system
        }
        return parsed
    }

    public func saveThemeMode(_ mode: BrowserThemeMode) {
        userDefaults?.set(mode.rawValue, forKey: Keys.themeMode)
    }

    public func loadStartupBehavior() -> StartupPageBehavior {
        guard let raw = userDefaults?.string(forKey: Keys.startupBehavior),
              let parsed = StartupPageBehavior(rawValue: raw)
        else {
            return .newTab
        }
        return parsed
    }

    public func saveStartupBehavior(_ behavior: StartupPageBehavior) {
        userDefaults?.set(behavior.rawValue, forKey: Keys.startupBehavior)
    }

    public func loadFontSizePreset() -> FontSizePreset {
        if let raw = userDefaults?.string(forKey: Keys.fontSizePreset),
           let parsed = FontSizePreset(rawValue: raw)
        {
            return parsed
        }
        return FontSizePreset.nearest(forPointSize: loadDefaultFontSizePt())
    }

    public func saveFontSizePreset(_ preset: FontSizePreset) {
        userDefaults?.set(preset.rawValue, forKey: Keys.fontSizePreset)
        saveInt(preset.pointSize, forKey: Keys.defaultFontSizePt)
    }

    public func loadSidePanelDisplayBehavior(fallbackEnabled: Bool = true) -> SidePanelDisplayBehavior {
        if let raw = userDefaults?.string(forKey: Keys.sidePanelDisplayBehavior),
           let parsed = SidePanelDisplayBehavior(rawValue: raw)
        {
            return parsed
        }
        return fallbackEnabled ? .always : .never
    }

    public func saveSidePanelDisplayBehavior(_ behavior: SidePanelDisplayBehavior) {
        userDefaults?.set(behavior.rawValue, forKey: Keys.sidePanelDisplayBehavior)
    }

    public func loadUseVerticalTabs() -> Bool {
        loadBool(forKey: Keys.useVerticalTabs, default: false)
    }

    public func saveUseVerticalTabs(_ enabled: Bool) {
        saveBool(enabled, forKey: Keys.useVerticalTabs)
    }

    public func loadSidePanelPosition() -> SidePanelPosition {
        guard let raw = userDefaults?.string(forKey: Keys.sidePanelPosition),
              let parsed = SidePanelPosition(rawValue: raw)
        else {
            return .right
        }
        return parsed
    }

    public func saveSidePanelPosition(_ position: SidePanelPosition) {
        userDefaults?.set(position.rawValue, forKey: Keys.sidePanelPosition)
    }

    public func loadHomeButtonDestination() -> HomeButtonDestination {
        guard let raw = userDefaults?.string(forKey: Keys.homeButtonDestination),
              let parsed = HomeButtonDestination(rawValue: raw)
        else {
            return .newTab
        }
        return parsed
    }

    public func saveHomeButtonDestination(_ destination: HomeButtonDestination) {
        userDefaults?.set(destination.rawValue, forKey: Keys.homeButtonDestination)
    }

    public func loadShowAllBookmarksButton() -> Bool {
        loadBool(forKey: Keys.showAllBookmarksButton, default: true)
    }

    public func saveShowAllBookmarksButton(_ visible: Bool) {
        saveBool(visible, forKey: Keys.showAllBookmarksButton)
    }

    public func loadShowAiToolboxButton() -> Bool {
        loadBool(forKey: Keys.showAiToolboxButton, default: true)
    }

    public func saveShowAiToolboxButton(_ visible: Bool) {
        saveBool(visible, forKey: Keys.showAiToolboxButton)
    }

    public func loadShowWorkflowRecorderButton() -> Bool {
        loadBool(forKey: Keys.showWorkflowRecorderButton, default: true)
    }

    public func saveShowWorkflowRecorderButton(_ visible: Bool) {
        saveBool(visible, forKey: Keys.showWorkflowRecorderButton)
    }

    public func loadDefaultFontFamily() -> DefaultFontFamily {
        guard let raw = userDefaults?.string(forKey: Keys.defaultFontFamily),
              let parsed = DefaultFontFamily(rawValue: raw)
        else {
            return .system
        }
        return parsed
    }

    public func saveDefaultFontFamily(_ family: DefaultFontFamily) {
        userDefaults?.set(family.rawValue, forKey: Keys.defaultFontFamily)
    }

    public func loadMediaAutoplayPolicy() -> MediaAutoplayPolicy {
        guard let raw = userDefaults?.string(forKey: Keys.mediaAutoplayPolicy),
              let parsed = MediaAutoplayPolicy(rawValue: raw)
        else {
            return .blockAudio
        }
        return parsed
    }

    public func saveMediaAutoplayPolicy(_ policy: MediaAutoplayPolicy) {
        userDefaults?.set(policy.rawValue, forKey: Keys.mediaAutoplayPolicy)
    }

    public func loadPdfViewingMode(fallbackBuiltInEnabled: Bool = true) -> PdfViewingMode {
        if let raw = userDefaults?.string(forKey: Keys.pdfViewingMode),
           let parsed = PdfViewingMode(rawValue: raw)
        {
            return parsed
        }
        return fallbackBuiltInEnabled ? .openInBrowser : .download
    }

    public func savePdfViewingMode(_ mode: PdfViewingMode) {
        userDefaults?.set(mode.rawValue, forKey: Keys.pdfViewingMode)
        saveBool(mode == .openInBrowser, forKey: Keys.builtInPdfViewerEnabled)
    }

    public func loadSitePermission(forKey key: String, default defaultPolicy: SitePermissionPolicy = .ask) -> SitePermissionPolicy {
        guard let raw = userDefaults?.string(forKey: key),
              let parsed = SitePermissionPolicy(rawValue: raw)
        else {
            return defaultPolicy
        }
        return parsed
    }

    public func saveSitePermission(_ policy: SitePermissionPolicy, forKey key: String) {
        userDefaults?.set(policy.rawValue, forKey: key)
    }

    public func loadHttpsUpgradeLevel(fallbackEnabled: Bool = true) -> HttpsUpgradeLevel {
        if let raw = userDefaults?.string(forKey: Keys.httpsUpgradeLevel),
           let parsed = HttpsUpgradeLevel(rawValue: raw)
        {
            return parsed
        }
        return fallbackEnabled ? .standard : .disabled
    }

    public func saveHttpsUpgradeLevel(_ level: HttpsUpgradeLevel) {
        userDefaults?.set(level.rawValue, forKey: Keys.httpsUpgradeLevel)
    }

    public func loadFingerprintingBlockingLevel(fallbackEnabled: Bool = true) -> FingerprintingBlockingLevel {
        if let raw = userDefaults?.string(forKey: Keys.fingerprintingBlockingLevel),
           let parsed = FingerprintingBlockingLevel(rawValue: raw)
        {
            return parsed
        }
        return fallbackEnabled ? .standard : .disabled
    }

    public func saveFingerprintingBlockingLevel(_ level: FingerprintingBlockingLevel) {
        userDefaults?.set(level.rawValue, forKey: Keys.fingerprintingBlockingLevel)
    }

    public func loadSafeBrowsingLevel(fallbackEnabled: Bool = true) -> SafeBrowsingLevel {
        if let raw = userDefaults?.string(forKey: Keys.safeBrowsingLevel),
           let parsed = SafeBrowsingLevel(rawValue: raw)
        {
            return parsed
        }
        return fallbackEnabled ? .standard : .none
    }

    public func saveSafeBrowsingLevel(_ level: SafeBrowsingLevel) {
        userDefaults?.set(level.rawValue, forKey: Keys.safeBrowsingLevel)
        saveBool(level.isEnabled, forKey: Keys.safeBrowsingProtectionEnabled)
    }

    public func loadDnsOverHttpsProvider() -> DnsOverHttpsProvider {
        guard let raw = userDefaults?.string(forKey: Keys.dnsOverHttpsProvider),
              let parsed = DnsOverHttpsProvider(rawValue: raw)
        else {
            return .osDefault
        }
        return parsed
    }

    public func saveDnsOverHttpsProvider(_ provider: DnsOverHttpsProvider) {
        userDefaults?.set(provider.rawValue, forKey: Keys.dnsOverHttpsProvider)
    }

    public func loadPrivateWindowSearchEngine() -> SearchEnginePreference {
        guard let raw = userDefaults?.string(forKey: Keys.privateWindowSearchEngine),
              let parsed = SearchEnginePreference(rawValue: raw)
        else {
            return .duckDuckGo
        }
        return parsed
    }

    public func savePrivateWindowSearchEngine(_ engine: SearchEnginePreference) {
        userDefaults?.set(engine.rawValue, forKey: Keys.privateWindowSearchEngine)
    }

    public func loadDefaultExtendedSearchEngine() -> ExtendedSearchEngine {
        if let raw = userDefaults?.string(forKey: Keys.defaultExtendedSearchEngine),
           let parsed = ExtendedSearchEngine(rawValue: raw)
        {
            return parsed
        }
        return ExtendedSearchEngine(legacy: SearchEnginePreference.load(from: userDefaults))
    }

    public func saveDefaultExtendedSearchEngine(_ engine: ExtendedSearchEngine) {
        userDefaults?.set(engine.rawValue, forKey: Keys.defaultExtendedSearchEngine)
        if let legacy = engine.legacyPreference {
            legacy.save(to: userDefaults)
        }
    }

    public func loadPrivateExtendedSearchEngine() -> ExtendedSearchEngine {
        if let raw = userDefaults?.string(forKey: Keys.privateExtendedSearchEngine),
           let parsed = ExtendedSearchEngine(rawValue: raw)
        {
            return parsed
        }
        return ExtendedSearchEngine(legacy: loadPrivateWindowSearchEngine())
    }

    public func savePrivateExtendedSearchEngine(_ engine: ExtendedSearchEngine) {
        userDefaults?.set(engine.rawValue, forKey: Keys.privateExtendedSearchEngine)
        if let legacy = engine.legacyPreference {
            savePrivateWindowSearchEngine(legacy)
        }
    }

    public func loadInterfaceDisplayLanguage() -> InterfaceDisplayLanguage {
        if let raw = userDefaults?.string(forKey: Keys.interfaceDisplayLanguage),
           let parsed = InterfaceDisplayLanguage(rawValue: raw)
        {
            return parsed
        }
        let firstLang = loadPreferredLanguages().first ?? "zh-TW"
        return InterfaceDisplayLanguage.from(languageCode: firstLang)
    }

    public func saveInterfaceDisplayLanguage(_ language: InterfaceDisplayLanguage) {
        userDefaults?.set(language.rawValue, forKey: Keys.interfaceDisplayLanguage)
    }

    public func loadCaptionTextSize() -> CaptionTextSize {
        guard let raw = userDefaults?.string(forKey: Keys.captionTextSize),
              let parsed = CaptionTextSize(rawValue: raw)
        else {
            return .medium
        }
        return parsed
    }

    public func saveCaptionTextSize(_ size: CaptionTextSize) {
        userDefaults?.set(size.rawValue, forKey: Keys.captionTextSize)
    }

    public func loadDefaultPageZoomPercent() -> Int {
        let raw = loadInt(forKey: Keys.defaultPageZoomPercent, default: Self.defaultPageZoomPercent)
        return Self.supportedZoomPercents.contains(raw) ? raw : Self.defaultPageZoomPercent
    }

    public func loadDefaultFontSizePt() -> Int {
        let raw = loadInt(forKey: Keys.defaultFontSizePt, default: Self.defaultFontSizePt)
        return Self.supportedFontSizesPt.contains(raw) ? raw : Self.defaultFontSizePt
    }

    public func loadMinimumFontSizePt() -> Int {
        let raw = loadInt(forKey: Keys.minimumFontSizePt, default: Self.defaultMinimumFontSizePt)
        return Self.supportedMinimumFontSizesPt.contains(raw) ? raw : Self.defaultMinimumFontSizePt
    }

    public func loadPreferredLanguages() -> [String] {
        let stored = loadStringArray(forKey: Keys.preferredLanguages, default: Self.defaultPreferredLanguages)
        let cleaned = stored
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return cleaned.isEmpty ? Self.defaultPreferredLanguages : cleaned
    }

    public func loadDownloadDirectoryPath() -> String {
        let fallback = Self.defaultDownloadDirectoryPath
        guard let raw = userDefaults?.string(forKey: Keys.downloadDirectoryPath)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else {
            return fallback
        }
        return (raw as NSString).expandingTildeInPath
    }

    public func loadDefaultAutofillProviderMode() -> AutofillDefaultProviderMode {
        guard let raw = userDefaults?.string(forKey: Keys.defaultAutofillProviderMode),
              let mode = AutofillDefaultProviderMode(rawValue: raw)
        else {
            return .extensionPreferred
        }
        return mode
    }

    public func saveDefaultAutofillProviderMode(_ mode: AutofillDefaultProviderMode) {
        userDefaults?.set(mode.rawValue, forKey: Keys.defaultAutofillProviderMode)
    }

    /// Resets non-secret browsing preferences (Appearance, Content, Shields, Privacy, Search,
    /// Downloads, Languages, Accessibility, System, and Get Started startup behavior) back to safe defaults.
    /// Does NOT touch macOS Keychain secrets, saved password/payment metadata, saved addresses, or bookmarks.
    public func resetResettablePreferences() {
        guard let userDefaults else { return }
        let keysToReset: [String] = [
            Keys.profileDisplayName,
            Keys.profileAccentColorHex,
            Keys.startupBehavior,
            Keys.startupSpecificURLs,
            Keys.themeMode,
            Keys.defaultPageZoomPercent,
            Keys.defaultFontSizePt,
            Keys.fontSizePreset,
            Keys.sidePanelDisplayBehavior,
            Keys.sidePanelPosition,
            Keys.homeButtonDestination,
            Keys.homeButtonCustomURL,
            Keys.showAllBookmarksButton,
            Keys.showAiToolboxButton,
            Keys.showWorkflowRecorderButton,
            Keys.newTabUseAuroraBackground,
            Keys.newTabShowStatsCard,
            Keys.newTabShowQuickAccessCard,
            Keys.defaultFontFamily,
            Keys.mediaAutoplayPolicy,
            Keys.pdfViewingMode,
            Keys.youtubeLive4xGuardEnabled,
            Keys.autoReaderModeEnabled,
            Keys.sitePermissionLocation,
            Keys.sitePermissionCamera,
            Keys.sitePermissionMicrophone,
            Keys.sitePermissionNotifications,
            Keys.sitePermissionClipboard,
            Keys.httpsUpgradeLevel,
            Keys.fingerprintingBlockingLevel,
            Keys.blockScriptsByDefault,
            Keys.blockSocialEmbeds,
            Keys.sendDoNotTrackHeader,
            Keys.safeBrowsingProtectionEnabled,
            Keys.safeBrowsingLevel,
            Keys.dnsOverHttpsProvider,
            Keys.privateWindowSearchEngine,
            Keys.defaultExtendedSearchEngine,
            Keys.privateExtendedSearchEngine,
            Keys.builtInPdfViewerEnabled,
            Keys.mediaRouterEnabled,
            Keys.defaultAutofillProviderMode,
            Keys.requireAuthBeforePaymentAutofill,
            Keys.savePaymentSecurityCodes,
            Keys.allowSitesToCheckPaymentMethods,
            Keys.allowAutofillInIncognito,
            Keys.interfaceDisplayLanguage,
            Keys.preferredLanguages,
            Keys.spellCheckEnabled,
            Keys.offerPageTranslation,
            Keys.downloadDirectoryPath,
            Keys.askWhereToSaveBeforeDownload,
            Keys.highContrastEnabled,
            Keys.highlightKeyboardFocus,
            Keys.respectReduceMotion,
            Keys.caretBrowsingEnabled,
            Keys.liveCaptionsEnabled,
            Keys.captionTextSize,
            Keys.minimumFontSizePt,
            Keys.hardwareAccelerationEnabled,
            Keys.continueRunningInBackground,
        ]
        for key in keysToReset {
            userDefaults.removeObject(forKey: key)
        }
    }
}
