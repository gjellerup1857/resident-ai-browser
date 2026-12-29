import AppKit
import Combine
import Foundation
import PrismCoreBindings
import PrismCoreService
import PrismSecurity

/// Settings sections ordered to match Brave Browser for macOS (`prism://settings/...`),
/// strictly excluding non-Prism features (Web3, Rewards, VPN, Tor, Sync).
public enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    // Group 1: Core Browser Settings (7 sections)
    case migration = "migration"
    case appearance = "appearance"
    case content = "content"
    case shields = "shields"
    case security = "security"
    case searchEngine = "search_engine"
    case extensions = "extensions"

    // Group 2: Advanced & System Settings (5 sections)
    case autofill = "autofill"
    case languages = "languages"
    case downloads = "downloads"
    case accessibility = "accessibility"
    case system = "system"

    // Group 3: Project Prism AI & Local MCP (3 sections)
    case oraAI = "ora_ai"
    case aiEngines = "ai_engines"
    case localMcp = "local_mcp"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .migration:
            return "開始使用"
        case .appearance:
            return "外觀"
        case .content:
            return "內容"
        case .shields:
            return "防護"
        case .security:
            return "隱私權和安全性"
        case .searchEngine:
            return "搜尋引擎"
        case .extensions:
            return "擴充功能"
        case .autofill:
            return "自動填入和密碼"
        case .languages:
            return "語言"
        case .downloads:
            return "下載"
        case .accessibility:
            return "無障礙設定"
        case .system:
            return "系統"
        case .oraAI:
            return "Ora AI"
        case .aiEngines:
            return "AI 引擎與金鑰"
        case .localMcp:
            return "本機 MCP"
        }
    }

    public var subtitle: String {
        switch self {
        case .migration:
            return "設定檔、啟動行為與書籤匯入"
        case .appearance:
            return "佈景主題、縮放、書籤列與側邊欄"
        case .content:
            return "新分頁、字型、媒體播放與網站權限"
        case .shields:
            return "追蹤器、廣告、HTTPS、Cookie 與指紋防護"
        case .security:
            return "瀏覽資料、安全瀏覽、DNS 與進階安全策略"
        case .searchEngine:
            return "一般視窗與無痕視窗的預設搜尋引擎"
        case .extensions:
            return "擴充功能、線上商店與開發人員模式"
        case .autofill:
            return "密碼、地址與付款方式"
        case .languages:
            return "介面顯示語言、偏好語言與拼字檢查"
        case .downloads:
            return "下載位置與儲存偏好"
        case .accessibility:
            return "縮放、對比度、動態效果與輔助字幕"
        case .system:
            return "背景執行、硬體加速、分頁休眠與重設"
        case .oraAI:
            return "管理 Ora AI 預設平台與模型設定"
        case .aiEngines:
            return "管理 AI 供應商金鑰與本機端點"
        case .localMcp:
            return "本機 MCP 伺服器與客戶端設定"
        }
    }

    public var symbolName: String {
        switch self {
        case .migration:
            return "paperplane"
        case .appearance:
            return "paintpalette"
        case .content:
            return "doc.richtext"
        case .shields:
            return "shield"
        case .security:
            return "lock"
        case .searchEngine:
            return "magnifyingglass"
        case .extensions:
            return "puzzlepiece.extension"
        case .autofill:
            return "list.bullet.rectangle.portrait"
        case .languages:
            return "character.bubble"
        case .downloads:
            return "arrow.down.to.line"
        case .accessibility:
            return "figure.arms.open"
        case .system:
            return "gearshape"
        case .oraAI:
            return "sparkles"
        case .aiEngines:
            return "key.horizontal"
        case .localMcp:
            return "network"
        }
    }

    public var settingsURL: String {
        switch self {
        case .migration:
            return "prism://settings/getStarted"
        case .appearance:
            return "prism://settings/appearance"
        case .content:
            return "prism://settings/content"
        case .shields:
            return "prism://settings/shields"
        case .security:
            return "prism://settings/security"
        case .searchEngine:
            return "prism://settings/search"
        case .extensions:
            return "prism://settings/extensions"
        case .autofill:
            return "prism://settings/autofill"
        case .languages:
            return "prism://settings/languages"
        case .downloads:
            return "prism://settings/downloads"
        case .accessibility:
            return "prism://settings/accessibility"
        case .system:
            return "prism://settings/system"
        case .oraAI:
            return "prism://settings/ora-ai"
        case .aiEngines:
            return "prism://settings/ai"
        case .localMcp:
            return "prism://settings/mcp"
        }
    }

    public var pageTitle: String {
        "設定 - \(title)"
    }

    /// Maps a `prism://settings` URL (or subpath) to its corresponding `SettingsTab`.
    /// Empty path (`prism://settings`) defaults to `.appearance`.
    public static func from(settingsURL: String) -> SettingsTab? {
        guard let slug = AddressBarInputResolver.settingsSectionSlug(for: settingsURL) else {
            return nil
        }
        switch slug {
        case "", "appearance":
            return .appearance
        case "getstarted", "get-started", "migration":
            return .migration
        case "content":
            return .content
        case "shields":
            return .shields
        case "security", "privacy":
            return .security
        case "search", "search_engine":
            return .searchEngine
        case "extensions":
            return .extensions
        case "autofill", "passwords", "payments", "contactinfo", "contact-info", "addresses":
            return .autofill
        case "languages":
            return .languages
        case "downloads":
            return .downloads
        case "accessibility":
            return .accessibility
        case "system":
            return .system
        case "ora-ai", "ora_ai", "oraai":
            return .oraAI
        case "ai", "ai_engines":
            return .aiEngines
        case "mcp", "local_mcp":
            return .localMcp
        default:
            return nil
        }
    }

    public var searchKeywords: [String] {
        switch self {
        case .migration:
            return [
                "開始使用", "匯入", "書籤", "瀏覽歷史", "歷史", "設定檔", "個人資料",
                "啟動時", "預設瀏覽器", "權限",
                "get started", "brave", "chrome", "arc", "safari", "bookmark", "bookmarks",
                "history", "import", "migration", "profile", "startup", "default browser",
            ]
        case .appearance:
            return [
                "外觀", "主題", "深色", "淺色", "跟隨系統", "縮放", "字型", "書籤列", "分頁搜尋",
                "首頁", "自動完成", "側邊欄", "位置", "AI 智慧工具箱", "操作錄製", "工具列按鈕",
                "appearance", "theme", "dark", "light", "zoom", "font", "bookmarks bar",
                "tab search", "home button", "autocomplete", "side panel", "sidebar",
                "ai toolbox", "workflow recorder", "toolbar",
            ]
        case .content:
            return [
                "內容", "新分頁", "背景", "統計卡片", "快速存取", "字型", "自動播放", "媒體",
                "pdf", "權限", "定位", "相機", "麥克風", "通知", "剪貼簿", "youtube", "閱讀模式",
                "content", "new tab", "font", "autoplay", "media", "pdf", "permissions", "reader",
            ]
        case .shields:
            return [
                "防護", "廣告", "追蹤器", "封鎖", "指紋", "cookie", "https", "盾牌",
                "指令碼", "script", "社群嵌入", "social",
                "shields", "tracker", "adblock", "fingerprinting", "aggressive", "standard",
            ]
        case .security:
            return [
                "隱私", "隱私權", "安全", "刪除瀏覽資料", "清除快取", "清除歷史", "下載紀錄",
                "do not track", "dnt", "安全瀏覽", "dns", "doh", "cloudflare", "quad9", "nextdns",
                "敏感網域", "白名單", "紅燈", "汙點追蹤", "專家模式", "自動復原", "稽核",
                "security", "privacy", "clear browsing data", "cache", "safe browsing",
                "zero-ai", "touch id", "red-tier", "strict", "criticalonly",
                "expertautoapprove", "taint", "guard relaxed", "esc", "audit", "budget",
            ]
        case .searchEngine:
            return [
                "搜尋", "搜尋引擎", "網址列", "預設搜尋", "一般視窗", "無痕視窗", "私密視窗",
                "google", "duckduckgo", "brave search", "bing", "yahoo", "ecosia", "kagi", "startpage",
                "search", "search engine", "omnibox", "private window",
            ]
        case .extensions:
            return [
                "擴充功能", "外掛", "開發人員模式", "開發者模式", "解壓縮", "manifest",
                "chrome 線上應用程式商店", "web store", "pdf", "媒體路由",
                "extensions", "developer mode", "unpacked", "manifest.json", "chrome web store",
            ]
        case .autofill:
            return [
                "自動填入", "密碼", "密碼管理工具", "密碼管理器", "bitwarden", "1password", "預設",
                "自動登入", "聯絡資訊", "地址", "付款方式", "信用卡", "安全碼", "cvc",
                "無痕", "驗證身分", "keychain", "touch id",
                "autofill", "password", "passwords", "address", "addresses", "contactinfo",
                "payment", "payments", "credit card", "cvc", "login", "incognito", "bitwarden",
            ]
        case .languages:
            return [
                "語言", "語系", "介面語言", "顯示語言", "偏好語言", "拼字檢查", "翻譯",
                "繁體中文", "簡體中文", "英文", "日文",
                "languages", "language", "accept-language", "spell check", "translate", "locale", "zh-tw", "zh-cn", "en-us", "ja-jp",
            ]
        case .downloads:
            return [
                "下載", "下載位置", "資料夾", "儲存位置", "詢問",
                "downloads", "download", "folder", "directory", "save",
            ]
        case .accessibility:
            return [
                "無障礙", "輔助使用", "頁面縮放", "高對比", "鍵盤焦點", "焦點框", "減少動態",
                "游標瀏覽", "輔助字幕", "字幕", "最小字型",
                "accessibility", "a11y", "contrast", "focus", "reduce motion", "caret browsing", "captions", "minimum font",
            ]
        case .system:
            return [
                "系統", "休眠", "分頁", "記憶體", "閒置", "效能",
                "硬體加速", "背景執行", "背景應用程式", "代理伺服器", "網路設定", "重設", "還原預設",
                "system", "hibernation", "tab", "memory", "hardware acceleration", "gpu", "background", "proxy", "reset",
            ]
        case .oraAI:
            return [
                "ora", "ora ai", "ai", "助手", "對話", "模型", "免費模型", "openrouter",
            ]
        case .aiEngines:
            return [
                "ai", "引擎", "金鑰", "供應商", "本機模型", "端點",
                "keychain", "api key", "oauth", "byok", "openrouter", "openai",
                "anthropic", "claude", "gemini", "deepseek", "groq", "ollama",
            ]
        case .localMcp:
            return [
                "mcp", "本機", "伺服器", "客戶端", "連接埠", "埠號", "遠端", "隧道", "斷開",
                "127.0.0.1", "localhost", "cursor", "claude", "claude desktop", "gemini", "gemini cli",
                "chatgpt", "codex", "meta muse", "muse code", "antigravity", "openai", "cloudflared",
                "tunnel", "kill switch", "prism-mcp-stdio", "stdio", "streamable http", "oauth", "token", "json", "toml",
            ]
        }
    }
}

/// Display policy for the native Bookmarks Bar matching Brave Browser's appearance options.
public enum BookmarksBarDisplayMode: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case always
    case newTabOnly
    case never

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .always:
            return "永遠顯示"
        case .newTabOnly:
            return "僅在新分頁顯示"
        case .never:
            return "永不顯示"
        }
    }
}

/// Cross-window broadcast channel for Brave-style appearance and default Shields preferences.
public enum BraveAppearanceBroadcast {
    public static let didChangeBookmarksBarDisplayModeNotification = Notification.Name(
        "com.projectprism.browser.bookmarksBarDisplayModeDidChange"
    )
    public static let didChangeShowTabSearchButtonNotification = Notification.Name(
        "com.projectprism.browser.showTabSearchButtonDidChange"
    )
    public static let didChangeShowHomeButtonNotification = Notification.Name(
        "com.projectprism.browser.showHomeButtonDidChange"
    )
    public static let didChangeShowOmniboxSuggestionsNotification = Notification.Name(
        "com.projectprism.browser.showOmniboxSuggestionsDidChange"
    )
    public static let didChangeShowShieldsBlockedCountNotification = Notification.Name(
        "com.projectprism.browser.showShieldsBlockedCountDidChange"
    )
    public static let didChangeDefaultShieldLevelNotification = Notification.Name(
        "com.projectprism.browser.defaultShieldLevelDidChange"
    )

    public static let bookmarksBarDisplayModeUserInfoKey = "bookmarksBarDisplayMode"
    public static let isEnabledUserInfoKey = "isEnabled"
    public static let shieldLevelRawValueUserInfoKey = "shieldLevel"

    public static func postBookmarksBarDisplayModeChanged(
        _ mode: BookmarksBarDisplayMode,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeBookmarksBarDisplayModeNotification,
            object: nil,
            userInfo: [bookmarksBarDisplayModeUserInfoKey: mode.rawValue]
        )
    }

    public static func postShowTabSearchButtonChanged(
        _ enabled: Bool,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeShowTabSearchButtonNotification,
            object: nil,
            userInfo: [isEnabledUserInfoKey: enabled]
        )
    }

    public static func postShowHomeButtonChanged(
        _ enabled: Bool,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeShowHomeButtonNotification,
            object: nil,
            userInfo: [isEnabledUserInfoKey: enabled]
        )
    }

    public static func postShowOmniboxSuggestionsChanged(
        _ enabled: Bool,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeShowOmniboxSuggestionsNotification,
            object: nil,
            userInfo: [isEnabledUserInfoKey: enabled]
        )
    }

    public static func postShowShieldsBlockedCountChanged(
        _ enabled: Bool,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeShowShieldsBlockedCountNotification,
            object: nil,
            userInfo: [isEnabledUserInfoKey: enabled]
        )
    }

    public static func postDefaultShieldLevelChanged(
        _ level: ShieldMode,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeDefaultShieldLevelNotification,
            object: nil,
            userInfo: [shieldLevelRawValueUserInfoKey: Self.storageValue(for: level)]
        )
    }

    public static func storageValue(for mode: ShieldMode) -> String {
        switch mode {
        case .aggressive:
            return "aggressive"
        case .standard:
            return "standard"
        case .paused:
            return "paused"
        }
    }

    public static func shieldMode(from storageValue: String) -> ShieldMode? {
        switch storageValue.lowercased() {
        case "aggressive":
            return .aggressive
        case "standard":
            return .standard
        case "paused":
            return .paused
        default:
            return nil
        }
    }
}

/// Searchable index entry backing the top Settings search bar.
public struct SettingsSearchItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let section: SettingsTab
    public let title: String
    public let subtitle: String
    public let keywords: [String]

    public init(
        id: String,
        section: SettingsTab,
        title: String,
        subtitle: String,
        keywords: [String]
    ) {
        self.id = id
        self.section = section
        self.title = title
        self.subtitle = subtitle
        self.keywords = keywords
    }
}

/// Metadata descriptor for each provider key displayed in Settings -> AI 引擎與金鑰.
public struct ProviderKeyDescriptor: Identifiable, Sendable, Equatable {
    public let identifier: SecretKeyIdentifier
    public let title: String
    public let subtitle: String
    public let placeholder: String

    public var id: String { identifier.accountName }

    public static let allProviders: [ProviderKeyDescriptor] = [
        ProviderKeyDescriptor(
            identifier: .openRouterOAuthToken,
            title: "OpenRouter",
            subtitle: "OAuth 權杖或 API 金鑰（儲存於 macOS Keychain）",
            placeholder: "sk-or-..."
        ),
        ProviderKeyDescriptor(
            identifier: .openAiApiKey,
            title: "OpenAI",
            subtitle: "OpenAI API 金鑰（儲存於 macOS Keychain）",
            placeholder: "sk-..."
        ),
        ProviderKeyDescriptor(
            identifier: .anthropicApiKey,
            title: "Anthropic",
            subtitle: "Claude API 金鑰（儲存於 macOS Keychain）",
            placeholder: "sk-ant-..."
        ),
        ProviderKeyDescriptor(
            identifier: .geminiApiKey,
            title: "Google Gemini",
            subtitle: "Gemini API 金鑰（儲存於 macOS Keychain）",
            placeholder: "AIza..."
        ),
        ProviderKeyDescriptor(
            identifier: .deepSeekApiKey,
            title: "DeepSeek",
            subtitle: "DeepSeek API 金鑰（儲存於 macOS Keychain）",
            placeholder: "sk-..."
        ),
        ProviderKeyDescriptor(
            identifier: .groqApiKey,
            title: "Groq",
            subtitle: "Groq API 金鑰（儲存於 macOS Keychain）",
            placeholder: "gsk_..."
        ),
    ]
}

/// ViewModel backing the native macOS Settings page (`prism://settings/...` and `Cmd+,`).
///
/// Security invariants:
/// - All API keys, OAuth tokens, and saved website passwords are read and written EXCLUSIVELY through `PrismKeychainStore`.
/// - Secret values are never pre-populated in UI text fields and never written to JSON/SQLite/UserDefaults.
/// - Viewing or copying saved website passwords requires macOS Touch ID / system password via `LocalAuthGate`.
/// - Any relaxation of `SecurityPolicyConfig` MUST pass through `PrismCoreService.updateSecurityPolicyWithHumanAuth`
///   (Touch ID / macOS system password).
@MainActor
public final class SettingsViewModel: ObservableObject {
    public static let defaultOllamaEndpoint = "http://127.0.0.1:11434"
    public static let chromeWebStoreURL = "https://chromewebstore.google.com/"
    public static let defaultHibernationIdleMinutes: Int = 15
    public static let minHibernationIdleMinutes: Int = 1
    public static let maxHibernationIdleMinutes: Int = 120

    public static let cookieBlockingOptions: [String] = [
        "僅封鎖跨網站",
        "封鎖全部",
        "允許全部",
    ]

    public static let shieldLevelOptions: [ShieldMode] = [
        .paused,
        .standard,
        .aggressive,
    ]

    public static func displayName(for shieldLevel: ShieldMode) -> String {
        switch shieldLevel {
        case .aggressive:
            return "嚴格"
        case .standard:
            return "標準"
        case .paused:
            return "停用"
        }
    }

    private static let ollamaDefaultsKey = "com.projectprism.browser.ollamaEndpoint"
    private static let sidePanelEnabledDefaultsKey = "com.projectprism.browser.sidePanelEnabled"
    private static let sidePanelDefaultAiReadDefaultsKey = "com.projectprism.browser.sidePanelDefaultAiRead"
    private static let hibernationEnabledDefaultsKey = "com.projectprism.browser.tabHibernationEnabled"
    private static let hibernationIdleMinutesDefaultsKey = "com.projectprism.browser.tabHibernationIdleMinutes"

    private static let bookmarksBarDisplayModeDefaultsKey = "com.projectprism.browser.bookmarksBarDisplayMode"
    private static let showTabSearchButtonDefaultsKey = "com.projectprism.browser.showTabSearchButton"
    private static let showHomeButtonDefaultsKey = "com.projectprism.browser.showHomeButton"
    private static let showOmniboxSuggestionsDefaultsKey = "com.projectprism.browser.showOmniboxSuggestions"
    private static let showShieldsBlockedCountDefaultsKey = "com.projectprism.browser.showShieldsBlockedCount"
    private static let defaultShieldLevelDefaultsKey = "com.projectprism.browser.defaultShieldLevel"
    private static let upgradeHttpsEnabledDefaultsKey = "com.projectprism.browser.upgradeHttpsEnabled"
    private static let blockFingerprintingEnabledDefaultsKey = "com.projectprism.browser.blockFingerprintingEnabled"
    private static let cookieBlockingLevelDefaultsKey = "com.projectprism.browser.cookieBlockingLevel"

    public static let allSearchItems: [SettingsSearchItem] = [
        // 1. 開始使用 (.migration)
        SettingsSearchItem(
            id: "migration.profile_and_startup",
            section: .migration,
            title: "設定檔、啟動時與預設瀏覽器",
            subtitle: "設定檔名稱與代表色、啟動網頁選項及預設瀏覽器。",
            keywords: ["開始使用", "設定檔", "個人", "啟動", "特定網頁", "預設瀏覽器", "profile", "startup", "default browser"]
        ),
        SettingsSearchItem(
            id: "migration.import_data",
            section: .migration,
            title: "匯入書籤和設定",
            subtitle: "從 Brave、Chrome、Arc 或 Safari 匯入書籤與瀏覽歷史。",
            keywords: ["開始使用", "匯入", "書籤", "歷史", "brave", "chrome", "arc", "safari", "bookmark", "history", "import", "migration"]
        ),

        // 2. 外觀 (.appearance)
        SettingsSearchItem(
            id: "appearance.theme_and_zoom",
            section: .appearance,
            title: "外觀主題、網頁縮放與字型大小",
            subtitle: "切換系統、淺色或深色外觀，調整網頁縮放（25%–500%）與字型大小。",
            keywords: ["外觀", "主題", "深色", "淺色", "縮放", "字型", "theme", "dark", "light", "zoom", "font", "appearance"]
        ),
        SettingsSearchItem(
            id: "appearance.bookmarks_bar",
            section: .appearance,
            title: "書籤列顯示方式",
            subtitle: "選擇永遠顯示、僅在新分頁顯示或永不顯示。",
            keywords: ["書籤列", "書籤", "外觀", "新分頁", "bookmarks bar", "appearance"]
        ),
        SettingsSearchItem(
            id: "appearance.toolbar_controls",
            section: .appearance,
            title: "分頁搜尋按鈕、首頁按鈕、AI 智慧工具箱與操作錄製按鈕",
            subtitle: "自訂工具列按鈕顯示狀態與首頁按鈕目標網址。",
            keywords: [
                "分頁搜尋", "首頁", "工具列", "自動完成", "建議", "AI 智慧工具箱", "操作錄製",
                "tab search", "home button", "omnibox", "ai toolbox", "workflow recorder", "appearance",
            ]
        ),
        SettingsSearchItem(
            id: "appearance.side_panel",
            section: .appearance,
            title: "側邊欄顯示方式與位置",
            subtitle: "設定側邊欄為總是顯示、滑鼠移入顯示或永不顯示，並選擇左側或右側。",
            keywords: ["側邊欄", "位置", "外觀", "side panel", "sidebar"]
        ),

        // 3. 內容 (.content)
        SettingsSearchItem(
            id: "content.new_tab_dashboard",
            section: .content,
            title: "新分頁項目",
            subtitle: "顯示背景、統計資訊與快速存取。",
            keywords: ["內容", "新分頁", "背景", "統計", "快速存取", "content", "new tab"]
        ),
        SettingsSearchItem(
            id: "content.media_and_pdf",
            section: .content,
            title: "預設字型、自動播放與 PDF 檢視方式",
            subtitle: "設定預設字型、媒體自動播放與 PDF 開啟方式。",
            keywords: ["內容", "字型", "自動播放", "媒體", "pdf", "youtube", "閱讀模式", "autoplay", "media", "reader"]
        ),
        SettingsSearchItem(
            id: "content.site_permissions",
            section: .content,
            title: "網站權限預設行為",
            subtitle: "設定定位、相機、麥克風、通知與剪貼簿的預設權限。",
            keywords: ["網站權限", "定位", "相機", "麥克風", "通知", "剪貼簿", "permissions", "location", "camera", "microphone"]
        ),

        // 4. 防護 (.shields)
        SettingsSearchItem(
            id: "shields.trackers_and_ads",
            section: .shields,
            title: "追蹤器與廣告封鎖",
            subtitle: "選擇停用、標準或嚴格封鎖層級與顯示封鎖計數。",
            keywords: ["防護", "shields", "追蹤器", "廣告", "封鎖", "計數", "嚴格", "標準", "tracker", "adblock"]
        ),
        SettingsSearchItem(
            id: "shields.https_fingerprint_cookies",
            section: .shields,
            title: "HTTPS 升級、Cookie、指紋追蹤與指令碼封鎖",
            subtitle: "設定 HTTPS 連線升級、Cookie 封鎖、指紋防護與指令碼開關。",
            keywords: ["https", "指紋", "cookie", "跨網站", "指令碼", "社群嵌入", "防護", "shields", "fingerprint", "scripts"]
        ),

        // 5. 隱私權和安全性 (.security)
        SettingsSearchItem(
            id: "security.clear_browsing_data",
            section: .security,
            title: "清除瀏覽資料",
            subtitle: "依時間範圍清除瀏覽紀錄、Cookie、快取檔案與下載紀錄。",
            keywords: ["清除瀏覽資料", "刪除瀏覽資料", "清除歷史", "清除快取", "cookie", "下載紀錄", "clear browsing data", "privacy"]
        ),
        SettingsSearchItem(
            id: "security.safe_browsing_and_dns",
            section: .security,
            title: "安全瀏覽與 DNS over HTTPS",
            subtitle: "調整安全瀏覽保護層級、DNS 供應商與 Do Not Track。",
            keywords: ["安全瀏覽", "dns", "doh", "cloudflare", "google", "quad9", "nextdns", "do not track", "dnt", "safe browsing"]
        ),
        SettingsSearchItem(
            id: "security.zero_ai_and_expert_mode",
            section: .security,
            title: "Zero-AI 敏感網域、紅燈確認策略與 Touch ID 解鎖",
            subtitle: "管理敏感網域白名單、紅燈確認策略、汙點追蹤與專家模式自動復原。",
            keywords: ["zero-ai", "敏感網域", "白名單", "紅燈", "汙點追蹤", "touch id", "自動復原", "專家模式", "agent", "步數"]
        ),

        // 6. 搜尋引擎 (.searchEngine)
        SettingsSearchItem(
            id: "search_engine.default",
            section: .searchEngine,
            title: "預設搜尋引擎（一般視窗與無痕視窗）",
            subtitle: "選擇 Google、DuckDuckGo、Brave Search、Bing、Yahoo、Ecosia、Kagi 或 Startpage。",
            keywords: ["搜尋", "搜尋引擎", "google", "duckduckgo", "brave search", "bing", "yahoo", "ecosia", "kagi", "startpage", "一般視窗", "無痕視窗"]
        ),

        // 7. 擴充功能 (.extensions)
        SettingsSearchItem(
            id: "extensions.store_and_developer",
            section: .extensions,
            title: "Chrome 線上應用程式商店與開發人員模式",
            subtitle: "前往線上應用程式商店或載入已解壓縮的本機擴充功能。",
            keywords: ["擴充功能", "開發人員模式", "開發者模式", "chrome", "應用程式商店", "manifest.json", "解壓縮", "extensions"]
        ),

        // 8. 自動填入和密碼 (.autofill)
        SettingsSearchItem(
            id: "autofill.passwords_keychain",
            section: .autofill,
            title: "自動填入和密碼（密碼管理工具、付款方式、聯絡資訊、Bitwarden 預設接管）",
            subtitle: "由 Bitwarden 取代瀏覽器原生自動填入，或透過 macOS Keychain 與 Touch ID 管理密碼、付款方式與地址。",
            keywords: ["自動填入", "密碼", "密碼管理工具", "bitwarden", "預設", "自動登入", "聯絡資訊", "地址", "付款方式", "信用卡", "安全碼", "無痕", "keychain", "touch id", "autofill", "password", "payments", "contactinfo"]
        ),

        // 9. 語言 (.languages)
        SettingsSearchItem(
            id: "languages.display_and_spellcheck",
            section: .languages,
            title: "介面顯示語言、偏好語言、翻譯與拼字檢查",
            subtitle: "切換繁體中文、簡體中文、English 或日本語，管理翻譯與拼字檢查。",
            keywords: ["語言", "介面語言", "偏好語言", "拼字檢查", "翻譯", "繁體中文", "簡體中文", "english", "日本語", "languages", "spell check"]
        ),

        // 10. 下載 (.downloads)
        SettingsSearchItem(
            id: "downloads.directory_and_prompt",
            section: .downloads,
            title: "下載儲存位置與下載前詢問",
            subtitle: "選擇預設下載資料夾並控制下載前是否詢問儲存位置。",
            keywords: ["下載", "下載位置", "資料夾", "儲存位置", "downloads", "directory", "folder"]
        ),

        // 11. 無障礙設定 (.accessibility)
        SettingsSearchItem(
            id: "accessibility.controls",
            section: .accessibility,
            title: "頁面縮放、高對比、減少動態、焦點框與輔助字幕",
            subtitle: "調整頁面縮放、高對比度、焦點強調、輔助字幕與最小字型。",
            keywords: ["無障礙", "頁面縮放", "高對比", "減少動態", "焦點框", "輔助字幕", "游標瀏覽", "最小字型", "accessibility"]
        ),

        // 12. 系統 (.system)
        SettingsSearchItem(
            id: "system.controls",
            section: .system,
            title: "背景應用程式、硬體加速、分頁休眠、代理與還原預設值",
            subtitle: "管理背景執行、硬體加速、分頁休眠門檻、系統代理設定與還原設定。",
            keywords: ["系統", "休眠", "分頁", "背景執行", "硬體加速", "代理", "重設", "還原預設", "system", "hibernation", "proxy", "reset"]
        ),

        // 13. Ora AI (.oraAI)
        SettingsSearchItem(
            id: "ora_ai.settings",
            section: .oraAI,
            title: "Ora AI",
            subtitle: "設定 Ora AI 預設平台、免費模型與頁面上下文偏好。",
            keywords: ["ora", "ora ai", "ai", "助手", "模型", "openrouter"]
        ),

        // 14. AI 引擎與金鑰 (.aiEngines)
        SettingsSearchItem(
            id: "ai_engines.provider_keys",
            section: .aiEngines,
            title: "AI 供應商金鑰與本機 Ollama 端點",
            subtitle: "管理 OpenRouter、OpenAI、Anthropic、Gemini、DeepSeek、Groq 金鑰與 Ollama 位址。",
            keywords: ["openrouter", "openai", "anthropic", "claude", "gemini", "deepseek", "groq", "keychain", "api key", "金鑰", "ollama"]
        ),

        // 15. 本機 MCP (.localMcp)
        SettingsSearchItem(
            id: "local_mcp.server",
            section: .localMcp,
            title: "本機 MCP 伺服器、遠端隧道與跨平台設定",
            subtitle: "控制 127.0.0.1 MCP 伺服器、Cloudflare / OpenAI 隧道、Kill Switch 與五大平台設定。",
            keywords: [
                "mcp", "127.0.0.1", "伺服器", "隧道", "cloudflared", "openai", "kill switch",
                "chatgpt", "codex", "toml", "gemini", "claude", "meta muse", "antigravity", "cursor",
                "prism-mcp-stdio", "stdio", "http", "oauth", "json",
            ]
        ),
    ]

    @Published public var selectedTab: SettingsTab = .appearance
    @Published public var searchQuery: String = ""

    // 1. Get Started (.migration) Profile, Startup & Default Browser State
    @Published public var profileDisplayName: String
    @Published public var profileAccentColorHex: UInt32
    @Published public var startupBehavior: StartupPageBehavior
    @Published public var startupSpecificURLs: [String]
    @Published public var draftStartupURL: String = ""
    @Published public private(set) var isDefaultWebBrowser: Bool = false
    @Published public private(set) var defaultBrowserStatusMessage: String?

    /// Optional integration hooks for multi-profile management in Get Started.
    public var onManageProfiles: (() -> Void)?
    public var onCreateProfile: (() -> Void)?
    /// Optional integration hook invoked when profile name or accent color changes in Get Started
    /// so `BrowserProfileManager` and toolbar profile avatars stay strictly synchronized.
    public var onUpdateActiveProfileAppearance: ((_ name: String?, _ accentColorHex: UInt32?) -> Void)?

    // 2. Appearance, Default Search Engine, Chrome Toggles, Side Panel & Tab Hibernation
    @Published public var themeMode: BrowserThemeMode
    @Published public var defaultPageZoomPercent: Int
    @Published public var defaultFontSizePt: Int
    @Published public var fontSizePreset: FontSizePreset
    @Published public var defaultSearchEngine: SearchEnginePreference
    @Published public var privateWindowSearchEngine: SearchEnginePreference
    @Published public var selectedSearchEngine: ExtendedSearchEngine
    @Published public var selectedPrivateSearchEngine: ExtendedSearchEngine
    @Published public var bookmarksBarDisplayMode: BookmarksBarDisplayMode
    @Published public var showTabSearchButton: Bool
    @Published public var showHomeButton: Bool
    @Published public var showAiToolboxButton: Bool
    @Published public var showWorkflowRecorderButton: Bool
    @Published public var homeButtonDestination: HomeButtonDestination
    @Published public var homeButtonCustomURL: String
    @Published public var showOmniboxSuggestions: Bool
    @Published public var isSidePanelEnabled: Bool
    @Published public var sidePanelDisplayBehavior: SidePanelDisplayBehavior
    @Published public var sidePanelPosition: SidePanelPosition
    @Published public var defaultSidePanelAiReadEnabled: Bool
    @Published public var isTabHibernationEnabled: Bool
    @Published public var tabHibernationIdleMinutes: Int
    @Published public private(set) var appearanceStatusMessage: String?

    // 3. Content (.content) State
    @Published public var newTabUseAuroraBackground: Bool
    @Published public var newTabShowStatsCard: Bool
    @Published public var newTabShowQuickAccessCard: Bool
    @Published public var defaultFontFamily: DefaultFontFamily
    @Published public var mediaAutoplayPolicy: MediaAutoplayPolicy
    @Published public var pdfViewingMode: PdfViewingMode
    @Published public var youtubeLive4xGuardEnabled: Bool
    @Published public var autoReaderModeEnabled: Bool
    @Published public var locationPermission: SitePermissionPolicy
    @Published public var cameraPermission: SitePermissionPolicy
    @Published public var microphonePermission: SitePermissionPolicy
    @Published public var notificationsPermission: SitePermissionPolicy
    @Published public var clipboardPermission: SitePermissionPolicy
    @Published public private(set) var contentStatusMessage: String?

    // 4. Global Shields Defaults (.shields)
    @Published public var showShieldsBlockedCount: Bool
    @Published public var defaultShieldLevel: ShieldMode
    @Published public var upgradeHttpsEnabled: Bool
    @Published public var httpsUpgradeLevel: HttpsUpgradeLevel
    @Published public var blockFingerprintingEnabled: Bool
    @Published public var fingerprintingBlockingLevel: FingerprintingBlockingLevel
    @Published public var cookieBlockingLevel: String
    @Published public var blockScriptsByDefault: Bool
    @Published public var blockSocialEmbeds: Bool
    @Published public private(set) var shieldsStatusMessage: String?

    // 5. Privacy, Clear Browsing Data & Security Expert Mode (.security)
    @Published public var clearBrowsingDataOptions: ClearBrowsingDataOptions = ClearBrowsingDataOptions()
    @Published public private(set) var lastClearBrowsingDataStatus: String?
    public var onPerformClearBrowsingData: ((ClearBrowsingDataOptions) -> ClearBrowsingDataOutcome)?
    public var onClearDownloadHistory: (() -> Void)?
    @Published public var sendDoNotTrackHeader: Bool
    @Published public var globalPrivacyControlEnabled: Bool
    @Published public var blockThirdPartyCookies: Bool
    @Published public var clearBrowsingDataOnExit: Bool
    @Published public var safeBrowsingProtectionEnabled: Bool
    @Published public var safeBrowsingLevel: SafeBrowsingLevel
    @Published public var dnsOverHttpsProvider: DnsOverHttpsProvider
    @Published public private(set) var activePolicy: SecurityPolicyConfig
    @Published public var draftPolicy: SecurityPolicyConfig
    @Published public var newAllowlistDomain: String = ""
    @Published public var isAuthenticating: Bool = false
    @Published public private(set) var securityStatusMessage: String?
    @Published public private(set) var securityErrorMessage: String?

    // 7. Extensions (.extensions)
    @Published public var developerModeEnabled: Bool
    @Published public private(set) var loadedExtensions: [LocalExtensionRecord]
    @Published public private(set) var installedChromeExtensions: [ChromeExtensionRecord]
    @Published public var chromeExtensionInstallInput: String = ""
    @Published public private(set) var isInstallingChromeExtension: Bool = false
    @Published public private(set) var pendingRestartExtensionIDs: Set<String> = []
    @Published public var builtInPdfViewerEnabled: Bool
    @Published public var mediaRouterEnabled: Bool
    public var onOpenChromeWebStore: (() -> Void)?
    public var onOpenExtensionURL: ((String) -> Void)?
    @Published public private(set) var extensionsStatusMessage: String?
    @Published public private(set) var extensionsErrorMessage: String?

    public var hasExtensionsPendingRestart: Bool {
        !pendingRestartExtensionIDs.isEmpty
    }

    // 8. Autofill & Passwords (.autofill) — Brave-style Subpages, Bitwarden Default Takeover & Keychain-Only Secrets
    @Published public var autofillSubpage: AutofillSubpage = .overview
    @Published public var defaultAutofillProviderMode: AutofillDefaultProviderMode
    @Published public var offerToSavePasswords: Bool
    @Published public var autoSignInEnabled: Bool
    @Published public var autofillAddressesEnabled: Bool
    @Published public var allowAutofillInIncognito: Bool
    @Published public private(set) var savedPasswordMetadata: [SavedPasswordMetadata]
    @Published public private(set) var savedAddresses: [SavedAddressRecord]
    @Published public private(set) var savedPaymentMethodMetadata: [SavedPaymentMethodMetadata]
    @Published public var paymentAutofillEnabled: Bool
    @Published public var requireAuthBeforePaymentAutofill: Bool
    @Published public var savePaymentSecurityCodes: Bool
    @Published public var allowSitesToCheckPaymentMethods: Bool
    @Published public private(set) var revealedPasswordByID: [String: String] = [:]
    @Published public private(set) var revealedCardNumberByID: [String: String] = [:]
    @Published public var focusedExtensionID: String?
    @Published public private(set) var autofillStatusMessage: String?
    @Published public private(set) var autofillErrorMessage: String?

    /// Returns the enabled third-party password manager extension currently acting as the
    /// candidate default autofill provider (prioritizing Bitwarden over other password managers).
    public var activeDefaultAutofillExtension: ChromeExtensionRecord? {
        LanguageDownloadAutofillApplier.preferredDefaultPasswordManagerExtension(
            in: installedChromeExtensions
        )
    }

    /// Returns `true` when an enabled password manager extension (e.g. Bitwarden) is currently
    /// replacing the browser's native password, payment method, and contact info autofill.
    public var isAutofillControlledByExtension: Bool {
        defaultAutofillProviderMode == .extensionPreferred && activeDefaultAutofillExtension != nil
    }

    /// Display name of the extension currently controlling browser autofill (localized for Bitwarden).
    public var controllingAutofillExtensionName: String? {
        guard let ext = activeDefaultAutofillExtension else { return nil }
        if LanguageDownloadAutofillApplier.bitwardenExtensionIDs.contains(ext.id.lowercased())
            || ext.name.lowercased().contains("bitwarden")
        {
            return "Bitwarden 密碼管理工具"
        }
        return ext.name
    }

    /// Returns the installed Bitwarden extension record (enabled or disabled), if present.
    public var installedBitwardenExtension: ChromeExtensionRecord? {
        installedChromeExtensions.first { record in
            let id = record.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return LanguageDownloadAutofillApplier.bitwardenExtensionIDs.contains(id)
                || record.name.lowercased().contains("bitwarden")
        }
    }

    // 9. Languages (.languages)
    @Published public var interfaceDisplayLanguage: InterfaceDisplayLanguage
    @Published public private(set) var preferredLanguages: [String]
    @Published public var spellCheckEnabled: Bool
    @Published public var offerPageTranslation: Bool
    @Published public private(set) var languagesStatusMessage: String?

    // 10. Downloads (.downloads)
    @Published public var downloadDirectoryPath: String
    @Published public var askWhereToSaveBeforeDownload: Bool
    public var onOpenDownloadsPage: (() -> Void)?
    @Published public private(set) var downloadsStatusMessage: String?
    @Published public private(set) var downloadsErrorMessage: String?

    // 11. Accessibility (.accessibility)
    @Published public var highContrastEnabled: Bool
    @Published public var highlightKeyboardFocus: Bool
    @Published public var respectReduceMotion: Bool
    @Published public var caretBrowsingEnabled: Bool
    @Published public var liveCaptionsEnabled: Bool
    @Published public var captionTextSize: CaptionTextSize
    @Published public var minimumFontSizePt: Int
    @Published public private(set) var accessibilityStatusMessage: String?

    // 12. System (.system) Controls
    @Published public var hardwareAccelerationEnabled: Bool
    @Published public var continueRunningInBackground: Bool
    @Published public var memorySaverMode: Bool
    @Published public var energySaverMode: Bool
    @Published public private(set) var systemStatusMessage: String?

    // 13. AI Engine & Keychain State (presence-only; plaintext secrets are never exposed to UI state)
    @Published public private(set) var configuredKeys: Set<SecretKeyIdentifier> = []
    @Published public var draftInputs: [SecretKeyIdentifier: String] = [:]
    @Published public var ollamaEndpoint: String
    @Published public private(set) var keyStatusMessage: String?
    @Published public private(set) var keyErrorMessage: String?

    // 14. Local MCP Server & External Client Config State
    @Published public private(set) var isMcpServerRunning: Bool = false
    @Published public private(set) var isMcpServerBusy: Bool = false
    @Published public private(set) var mcpBoundAddress: String?
    @Published public private(set) var mcpTokenFilePath: String?
    @Published public private(set) var mcpServerPID: Int32?
    @Published public private(set) var mcpKeychainSynced: Bool = false
    @Published public private(set) var isSessionBridgeRunning: Bool = false
    @Published public private(set) var sessionBridgeAddress: String?
    @Published public private(set) var customMcpTools: [CustomMcpToolDefinition] = []
    @Published public var mcpSelectedClient: McpClientKind = .antigravity
    @Published public var mcpSelectedTransport: McpTransportMode = .stdio
    @Published public var mcpUseStandaloneStdioBinary: Bool = true
    @Published public var mcpPortInput: String = "0"
    @Published public private(set) var mcpStatusMessage: String?
    @Published public private(set) var mcpErrorMessage: String?
    @Published public var selectedRemoteTunnelProvider: RemoteMcpTunnelProvider = .prismOfficialRelay
    @Published public var openAiTunnelIdInput: String = ""
    @Published public var remoteMcpFixedMode: RemoteMcpFixedDomainMode = .officialFreeRelay
    @Published public private(set) var officialRelayEndpointURL: String = ""
    @Published public var remoteMcpFixedHostnameInput: String = ""
    @Published public var remoteMcpFixedPortInput: String = String(RemoteMcpFixedDomainPreferences.defaultLocalPort)
    @Published public var remoteMcpTunnelTokenDraft: String = ""
    @Published public private(set) var isCloudflareTunnelTokenConfigured: Bool = false
    @Published public var remoteMcpAutoStartOnLaunch: Bool = true
    @Published public private(set) var isRemoteMcpTunnelRunning: Bool = false
    @Published public private(set) var isRemoteMcpTunnelBusy: Bool = false
    @Published public private(set) var activeRemoteTunnelProvider: RemoteMcpTunnelProvider?
    @Published public private(set) var remoteMcpPublicEndpoint: String?
    @Published public private(set) var remoteMcpTunnelID: String?
    @Published public private(set) var activeRemoteClientCount: Int = 0
    @Published public private(set) var remoteMcpErrorMessage: String?

    /// Stable preview URL derived from either the live tunnel, the permanent official free relay,
    /// or the configured custom fixed hostname.
    public var effectiveRemoteMcpFixedEndpoint: String? {
        if let active = remoteMcpPublicEndpoint, !active.isEmpty {
            return active
        }
        switch remoteMcpFixedMode {
        case .officialFreeRelay:
            return officialRelayEndpointURL.isEmpty ? nil : officialRelayEndpointURL
        case .customCloudflareDomain:
            let normalized = RemoteMcpTunnelController.normalizePublicHostname(remoteMcpFixedHostnameInput)
            guard RemoteMcpTunnelController.isValidPublicHostname(normalized) else { return nil }
            return "https://\(normalized)/mcp"
        }
    }

    // Browser Migration State (Brave / Chrome / Safari / Arc)
    @Published public private(set) var detectedBrowserProfiles: [DetectedBrowserProfile] = []
    @Published public private(set) var isMigrating: Bool = false
    @Published public private(set) var migrationReports: [MigrationReport] = []
    @Published public private(set) var storedMigrationSnapshot: BookmarkHistorySnapshot = .empty
    @Published public private(set) var migrationStatusMessage: String?
    @Published public private(set) var migrationErrorMessage: String?
    /// Background detection metadata retained for backwards compatibility with existing tests.
    /// NOT rendered as a persistent banner on open; UI displays `activeSafariPermissionError` only on explicit import failure.
    @Published public private(set) var safariPermissionGuidance: String?
    /// Shown in the UI ONLY when the user actively attempts a Safari import and it fails due to missing Full Disk Access.
    @Published public private(set) var activeSafariPermissionError: String?

    public let coreService: PrismCoreService
    public let keychainStore: PrismKeychainStore
    public let authGate: LocalAuthGate
    public let mcpServerController: LocalMcpServerController
    public let migrationCoordinator: BrowserMigrationCoordinator
    public let customMcpToolRegistry: WebToMcpToolRegistry
    public let chromeExtensionManager: ChromeExtensionManager
    public let oraAIConfigStore: OraAIConfigStore
    private let preferencesStore: UserDefaults?
    private let browserPrefs: BrowserPreferencesStore
    private let notificationCenter: NotificationCenter
    private let customToolsObserverBox = SettingsNotificationObserverBox()
    private let preferencesObserverBox: SettingsNotificationObserverBox
    private let combineSubscriptionBox = SettingsCombineSubscriptionBox()

    private static var isRunningUnderUnitTests: Bool {
        let env = ProcessInfo.processInfo.environment
        let processName = ProcessInfo.processInfo.processName.lowercased()
        return env["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
            || processName.contains("xctest")
            || processName.contains("testing-helper")
            || processName.contains("swiftpm-testing")
            || !Bundle.main.bundlePath.hasSuffix(".app")
    }

    public var isGuardRelaxed: Bool {
        activePolicy.isGuardRelaxed
    }

    /// Returns `true` when BOTH Zero-AI switches (Global + Ora AI) are turned off and
    /// all relaxable security defenses are suspended for authorized security testing.
    public var isDualZeroAiSecurityTestBypassActive: Bool {
        Self.isDualZeroAiSecurityTestBypassActive(
            policy: activePolicy,
            oraRespectsZeroAI: oraAIConfigStore.settings.respectZeroAIDomains
        )
    }

    /// Canonical Single Source of Truth determining whether Dual Zero-AI Security Test Bypass is active.
    public static func isDualZeroAiSecurityTestBypassActive(
        policy: SecurityPolicyConfig,
        oraRespectsZeroAI: Bool
    ) -> Bool {
        !policy.zeroAiDomainsEnabled
            && !oraRespectsZeroAI
            && policy.redActionPolicy == .expertAutoApprove
            && !policy.crossPaneTaintTrackingEnabled
    }

    /// Standard CSV string representing the user's ordered `Accept-Language` preference list.
    public var acceptLanguageCSV: String {
        preferredLanguages.joined(separator: ",")
    }

    /// Case-insensitive live search across all settings sections, titles, subtitles, and bilingual keywords.
    public var filteredSearchItems: [SettingsSearchItem] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return Self.allSearchItems
        }

        let tokens = trimmed
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)

        return Self.allSearchItems.filter { item in
            let searchableFields: [String] = [
                item.title,
                item.subtitle,
                item.section.title,
                item.section.subtitle,
            ] + item.keywords + item.section.searchKeywords

            return tokens.allSatisfy { token in
                searchableFields.contains { field in
                    field.localizedCaseInsensitiveContains(token)
                }
            }
        }
    }

    /// Clears the live settings search query.
    public func clearSearch() {
        searchQuery = ""
    }

    /// Navigates directly to the target section for a selected search result and clears the search query.
    public func selectSearchResult(_ item: SettingsSearchItem) {
        selectedTab = item.section
        searchQuery = ""
    }

    /// Shared builder for `McpClientConfigOptions` used across JSON snippets and ChatGPT Codex TOML.
    private func buildMcpClientConfigOptions() -> McpClientConfigOptions {
        let resolvedBinary = mcpServerController.lastExecutablePath
            ?? LocalMcpServerController.resolveExecutableURL().url?.path
            ?? McpClientConfigOptions.defaultBundledBinaryPath
        let resolvedStdioBinary = LocalMcpServerController.resolveStdioExecutableURL().url?.path
            ?? McpClientConfigOptions.defaultStdioBinaryPath
        let httpEndpoint = mcpBoundAddress.map { "http://\($0)/mcp" }
            ?? McpClientConfigOptions.defaultHttpEndpoint
        let configuredDataDir: String? = {
            let dir = coreService.dataDirectoryPath
            if dir.isEmpty || dir == ":memory:" {
                return PrismCoreService.defaultDataDirectoryURL().path
            }
            return dir
        }()
        let zeroAiPath: String? = coreService.zeroAiConfigPath.isEmpty ? nil : coreService.zeroAiConfigPath
        let trimmedDraftTunnelID = openAiTunnelIdInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTunnelID: String? = {
            if let activeID = remoteMcpTunnelID, RemoteMcpTunnelController.isValidTunnelID(activeID) {
                return activeID
            }
            if !trimmedDraftTunnelID.isEmpty, RemoteMcpTunnelController.isValidTunnelID(trimmedDraftTunnelID) {
                return trimmedDraftTunnelID
            }
            return nil
        }()

        return McpClientConfigOptions(
            serverName: McpClientConfigOptions.defaultServerName,
            executablePath: resolvedBinary,
            stdioExecutablePath: resolvedStdioBinary,
            useStandaloneStdioBinary: mcpUseStandaloneStdioBinary,
            dataDir: configuredDataDir,
            zeroAiConfigPath: zeroAiPath,
            httpEndpointURL: httpEndpoint,
            remoteHttpsEndpointURL: effectiveRemoteMcpFixedEndpoint,
            openaiTunnelID: effectiveTunnelID,
            tokenFilePath: mcpTokenFilePath
        )
    }

    /// Live JSON snippet for the selected external MCP client across all 5 major AI ecosystems + Cursor.
    /// Never embeds plaintext Bearer Tokens; HTTP mode uses `${PRISM_MCP_TOKEN}` placeholder exclusively.
    public var mcpGeneratedConfig: GeneratedMcpClientConfig? {
        try? McpClientConfigGenerator.generate(
            for: mcpSelectedClient,
            transport: mcpSelectedTransport,
            options: buildMcpClientConfigOptions()
        )
    }

    /// Live TOML configuration snippet for ChatGPT Codex Desktop / CLI (`~/.codex/config.toml`).
    public var mcpCodexTomlConfig: GeneratedCodexTomlConfig? {
        try? McpClientConfigGenerator.generateCodexToml(
            options: buildMcpClientConfigOptions(),
            preferStandaloneStdio: mcpUseStandaloneStdioBinary
        )
    }

    public init(
        coreService: PrismCoreService,
        keychainStore: PrismKeychainStore = .system(),
        authGate: LocalAuthGate = .live,
        preferencesStore: UserDefaults? = .standard,
        notificationCenter: NotificationCenter = .default,
        mcpServerController: LocalMcpServerController? = nil,
        migrationCoordinator: BrowserMigrationCoordinator? = nil,
        customMcpToolRegistry: WebToMcpToolRegistry = .shared,
        chromeExtensionManager: ChromeExtensionManager = .shared,
        oraAIConfigStore: OraAIConfigStore? = nil
    ) {
        self.coreService = coreService
        self.keychainStore = keychainStore
        self.authGate = authGate
        if let injectedController = mcpServerController {
            self.mcpServerController = injectedController
        } else if preferencesStore === UserDefaults.standard && !Self.isRunningUnderUnitTests {
            LocalMcpServerController.shared.configureKeychainStore(keychainStore)
            self.mcpServerController = LocalMcpServerController.shared
        } else {
            self.mcpServerController = LocalMcpServerController(keychainStore: keychainStore)
        }
        self.migrationCoordinator = migrationCoordinator
            ?? BrowserMigrationCoordinator(dataDirectoryPath: coreService.dataDirectoryPath)
        self.customMcpToolRegistry = customMcpToolRegistry
        self.chromeExtensionManager = chromeExtensionManager
        if let injectedOraStore = oraAIConfigStore {
            self.oraAIConfigStore = injectedOraStore
        } else if preferencesStore === UserDefaults.standard && !Self.isRunningUnderUnitTests {
            self.oraAIConfigStore = OraAIConfigStore.shared
        } else {
            self.oraAIConfigStore = OraAIConfigStore(
                keychainStore: keychainStore,
                userDefaults: preferencesStore
            )
        }
        self.preferencesStore = preferencesStore
        let prefs = BrowserPreferencesStore(userDefaults: preferencesStore)
        self.browserPrefs = prefs
        self.notificationCenter = notificationCenter
        self.preferencesObserverBox = SettingsNotificationObserverBox(center: notificationCenter)

        let currentPolicy = coreService.getSecurityPolicy()
        self.activePolicy = currentPolicy
        self.draftPolicy = currentPolicy

        // 1. Get Started
        self.profileDisplayName = prefs.loadString(
            forKey: BrowserPreferencesStore.Keys.profileDisplayName,
            default: BrowserPreferencesStore.defaultProfileDisplayName
        )
        self.profileAccentColorHex = prefs.loadUInt32(
            forKey: BrowserPreferencesStore.Keys.profileAccentColorHex,
            default: BrowserPreferencesStore.defaultProfileAccentColorHex
        )
        self.startupBehavior = prefs.loadStartupBehavior()
        self.startupSpecificURLs = prefs.loadStringArray(
            forKey: BrowserPreferencesStore.Keys.startupSpecificURLs,
            default: []
        )

        // 2. Appearance & Search Engines
        self.themeMode = prefs.loadThemeMode()
        self.defaultPageZoomPercent = prefs.loadDefaultPageZoomPercent()
        let loadedFontSizePt = prefs.loadDefaultFontSizePt()
        self.defaultFontSizePt = loadedFontSizePt
        self.fontSizePreset = prefs.loadFontSizePreset()

        self.defaultSearchEngine = SearchEnginePreference.load(from: preferencesStore)
        self.privateWindowSearchEngine = prefs.loadPrivateWindowSearchEngine()
        self.selectedSearchEngine = prefs.loadDefaultExtendedSearchEngine()
        self.selectedPrivateSearchEngine = prefs.loadPrivateExtendedSearchEngine()

        if let rawBarMode = preferencesStore?.string(forKey: Self.bookmarksBarDisplayModeDefaultsKey),
           let parsedBarMode = BookmarksBarDisplayMode(rawValue: rawBarMode)
        {
            self.bookmarksBarDisplayMode = parsedBarMode
        } else {
            self.bookmarksBarDisplayMode = .newTabOnly
        }

        if let store = preferencesStore, store.object(forKey: Self.showTabSearchButtonDefaultsKey) != nil {
            self.showTabSearchButton = store.bool(forKey: Self.showTabSearchButtonDefaultsKey)
        } else {
            self.showTabSearchButton = true
        }

        if let store = preferencesStore, store.object(forKey: Self.showHomeButtonDefaultsKey) != nil {
            self.showHomeButton = store.bool(forKey: Self.showHomeButtonDefaultsKey)
        } else {
            self.showHomeButton = false
        }

        self.showAiToolboxButton = prefs.loadShowAiToolboxButton()
        self.showWorkflowRecorderButton = prefs.loadShowWorkflowRecorderButton()

        self.homeButtonDestination = prefs.loadHomeButtonDestination()
        self.homeButtonCustomURL = prefs.loadString(
            forKey: BrowserPreferencesStore.Keys.homeButtonCustomURL,
            default: ""
        )

        if let store = preferencesStore, store.object(forKey: Self.showOmniboxSuggestionsDefaultsKey) != nil {
            self.showOmniboxSuggestions = store.bool(forKey: Self.showOmniboxSuggestionsDefaultsKey)
        } else {
            self.showOmniboxSuggestions = true
        }

        let loadedSidePanelEnabled: Bool
        if let store = preferencesStore, store.object(forKey: Self.sidePanelEnabledDefaultsKey) != nil {
            loadedSidePanelEnabled = store.bool(forKey: Self.sidePanelEnabledDefaultsKey)
        } else {
            loadedSidePanelEnabled = true
        }
        self.isSidePanelEnabled = loadedSidePanelEnabled
        self.sidePanelDisplayBehavior = prefs.loadSidePanelDisplayBehavior(fallbackEnabled: loadedSidePanelEnabled)
        self.sidePanelPosition = prefs.loadSidePanelPosition()

        if let store = preferencesStore, store.object(forKey: Self.sidePanelDefaultAiReadDefaultsKey) != nil {
            self.defaultSidePanelAiReadEnabled = store.bool(forKey: Self.sidePanelDefaultAiReadDefaultsKey)
        } else {
            self.defaultSidePanelAiReadEnabled = true
        }

        // 3. Content
        self.newTabUseAuroraBackground = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.newTabUseAuroraBackground,
            default: true
        )
        self.newTabShowStatsCard = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.newTabShowStatsCard,
            default: true
        )
        self.newTabShowQuickAccessCard = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.newTabShowQuickAccessCard,
            default: true
        )
        self.defaultFontFamily = prefs.loadDefaultFontFamily()
        self.mediaAutoplayPolicy = prefs.loadMediaAutoplayPolicy()
        let loadedBuiltInPdf = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.builtInPdfViewerEnabled,
            default: true
        )
        self.builtInPdfViewerEnabled = loadedBuiltInPdf
        self.pdfViewingMode = prefs.loadPdfViewingMode(fallbackBuiltInEnabled: loadedBuiltInPdf)
        self.youtubeLive4xGuardEnabled = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.youtubeLive4xGuardEnabled,
            default: true
        )
        self.autoReaderModeEnabled = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.autoReaderModeEnabled,
            default: false
        )
        self.locationPermission = prefs.loadSitePermission(
            forKey: BrowserPreferencesStore.Keys.sitePermissionLocation
        )
        self.cameraPermission = prefs.loadSitePermission(
            forKey: BrowserPreferencesStore.Keys.sitePermissionCamera
        )
        self.microphonePermission = prefs.loadSitePermission(
            forKey: BrowserPreferencesStore.Keys.sitePermissionMicrophone
        )
        self.notificationsPermission = prefs.loadSitePermission(
            forKey: BrowserPreferencesStore.Keys.sitePermissionNotifications
        )
        self.clipboardPermission = prefs.loadSitePermission(
            forKey: BrowserPreferencesStore.Keys.sitePermissionClipboard
        )

        // 4. Shields
        if let store = preferencesStore, store.object(forKey: Self.showShieldsBlockedCountDefaultsKey) != nil {
            self.showShieldsBlockedCount = store.bool(forKey: Self.showShieldsBlockedCountDefaultsKey)
        } else {
            self.showShieldsBlockedCount = true
        }

        if let rawShield = preferencesStore?.string(forKey: Self.defaultShieldLevelDefaultsKey),
           let parsedShield = BraveAppearanceBroadcast.shieldMode(from: rawShield)
        {
            self.defaultShieldLevel = parsedShield
        } else {
            self.defaultShieldLevel = .standard
        }

        let legacyUpgradeHttps: Bool
        if let store = preferencesStore, store.object(forKey: Self.upgradeHttpsEnabledDefaultsKey) != nil {
            legacyUpgradeHttps = store.bool(forKey: Self.upgradeHttpsEnabledDefaultsKey)
        } else {
            legacyUpgradeHttps = true
        }
        let resolvedHttpsLevel = prefs.loadHttpsUpgradeLevel(fallbackEnabled: legacyUpgradeHttps)
        self.httpsUpgradeLevel = resolvedHttpsLevel
        self.upgradeHttpsEnabled = resolvedHttpsLevel.isEnabled

        let legacyBlockFingerprint: Bool
        if let store = preferencesStore, store.object(forKey: Self.blockFingerprintingEnabledDefaultsKey) != nil {
            legacyBlockFingerprint = store.bool(forKey: Self.blockFingerprintingEnabledDefaultsKey)
        } else {
            legacyBlockFingerprint = true
        }
        let resolvedFingerprintLevel = prefs.loadFingerprintingBlockingLevel(fallbackEnabled: legacyBlockFingerprint)
        self.fingerprintingBlockingLevel = resolvedFingerprintLevel
        self.blockFingerprintingEnabled = resolvedFingerprintLevel.isEnabled

        let resolvedCookieBlockingLevel: String
        if let savedCookie = preferencesStore?.string(forKey: Self.cookieBlockingLevelDefaultsKey) {
            resolvedCookieBlockingLevel = Self.normalizeCookieBlockingLevel(savedCookie)
        } else {
            resolvedCookieBlockingLevel = "僅封鎖跨網站"
        }
        self.cookieBlockingLevel = resolvedCookieBlockingLevel

        self.blockScriptsByDefault = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.blockScriptsByDefault,
            default: false
        )
        self.blockSocialEmbeds = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.blockSocialEmbeds,
            default: true
        )

        // 5. Privacy & Security (Extended)
        self.sendDoNotTrackHeader = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.sendDoNotTrackHeader,
            default: true
        )
        self.globalPrivacyControlEnabled = prefs.loadBool(
            forKey: PrivacyAndClearDataApplier.Keys.globalPrivacyControl,
            default: true
        )
        self.blockThirdPartyCookies = prefs.loadBool(
            forKey: PrivacyAndClearDataApplier.Keys.blockThirdPartyCookies,
            default: resolvedCookieBlockingLevel != "允許全部"
        )
        self.clearBrowsingDataOnExit = prefs.loadBool(
            forKey: PrivacyAndClearDataApplier.Keys.clearBrowsingDataOnExit,
            default: false
        )
        let legacySafeBrowsing = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.safeBrowsingProtectionEnabled,
            default: true
        )
        let resolvedSafeBrowsingLevel = prefs.loadSafeBrowsingLevel(fallbackEnabled: legacySafeBrowsing)
        self.safeBrowsingLevel = resolvedSafeBrowsingLevel
        self.safeBrowsingProtectionEnabled = resolvedSafeBrowsingLevel.isEnabled
        self.dnsOverHttpsProvider = prefs.loadDnsOverHttpsProvider()

        // 7. Extensions
        self.developerModeEnabled = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.developerModeEnabled,
            default: false
        )
        self.loadedExtensions = prefs.loadCodable(
            [LocalExtensionRecord].self,
            forKey: BrowserPreferencesStore.Keys.loadedExtensions,
            default: []
        )
        let initialChromeExtensions = chromeExtensionManager.extensions
        self.installedChromeExtensions = initialChromeExtensions
        self.pendingRestartExtensionIDs = Set(
            initialChromeExtensions
                .filter { chromeExtensionManager.requiresRestartToActivate($0) }
                .map(\.id)
        )
        self.mediaRouterEnabled = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.mediaRouterEnabled,
            default: true
        )

        // 8. Autofill & Passwords
        self.defaultAutofillProviderMode = prefs.loadDefaultAutofillProviderMode()
        self.offerToSavePasswords = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.offerToSavePasswords,
            default: true
        )
        self.autoSignInEnabled = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.autoSignInEnabled,
            default: false
        )
        self.autofillAddressesEnabled = prefs.loadBool(
            forKey: LanguageDownloadAutofillApplier.autofillAddressesEnabledDefaultsKey,
            default: true
        )
        self.allowAutofillInIncognito = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.allowAutofillInIncognito,
            default: false
        )
        self.savedPasswordMetadata = prefs.loadCodable(
            [SavedPasswordMetadata].self,
            forKey: BrowserPreferencesStore.Keys.savedPasswordMetadata,
            default: []
        )
        self.savedAddresses = prefs.loadCodable(
            [SavedAddressRecord].self,
            forKey: BrowserPreferencesStore.Keys.savedAddresses,
            default: []
        )
        self.savedPaymentMethodMetadata = prefs.loadCodable(
            [SavedPaymentMethodMetadata].self,
            forKey: BrowserPreferencesStore.Keys.savedPaymentMethodMetadata,
            default: []
        )
        self.paymentAutofillEnabled = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.paymentAutofillEnabled,
            default: false
        )
        self.requireAuthBeforePaymentAutofill = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.requireAuthBeforePaymentAutofill,
            default: false
        )
        self.savePaymentSecurityCodes = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.savePaymentSecurityCodes,
            default: true
        )
        self.allowSitesToCheckPaymentMethods = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.allowSitesToCheckPaymentMethods,
            default: true
        )

        // 9. Languages
        self.preferredLanguages = prefs.loadPreferredLanguages()
        self.interfaceDisplayLanguage = prefs.loadInterfaceDisplayLanguage()
        self.spellCheckEnabled = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.spellCheckEnabled,
            default: true
        )
        self.offerPageTranslation = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.offerPageTranslation,
            default: true
        )

        // 10. Downloads
        self.downloadDirectoryPath = prefs.loadDownloadDirectoryPath()
        self.askWhereToSaveBeforeDownload = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.askWhereToSaveBeforeDownload,
            default: false
        )

        // 11. Accessibility
        self.highContrastEnabled = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.highContrastEnabled,
            default: false
        )
        self.highlightKeyboardFocus = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.highlightKeyboardFocus,
            default: true
        )
        self.respectReduceMotion = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.respectReduceMotion,
            default: true
        )
        self.caretBrowsingEnabled = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.caretBrowsingEnabled,
            default: false
        )
        self.liveCaptionsEnabled = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.liveCaptionsEnabled,
            default: false
        )
        self.captionTextSize = prefs.loadCaptionTextSize()
        self.minimumFontSizePt = prefs.loadMinimumFontSizePt()

        // 12. System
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

        self.hardwareAccelerationEnabled = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.hardwareAccelerationEnabled,
            default: true
        )
        self.continueRunningInBackground = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.continueRunningInBackground,
            default: false
        )
        self.memorySaverMode = prefs.loadBool(
            forKey: AccessibilitySystemNotificationKeys.memorySaverModeDefaultsKey,
            default: false
        )
        self.energySaverMode = prefs.loadBool(
            forKey: AccessibilitySystemNotificationKeys.energySaverModeDefaultsKey,
            default: false
        )

        // 13. AI Engines
        let savedOllama = preferencesStore?.string(forKey: Self.ollamaDefaultsKey)
        self.ollamaEndpoint = Self.sanitizeOllamaEndpoint(savedOllama) ?? Self.defaultOllamaEndpoint

        // 14. Persistent Fixed-Domain Remote MCP Preferences
        let fixedRemotePrefs = RemoteMcpFixedDomainPreferences.load(from: preferencesStore)
        self.remoteMcpFixedMode = fixedRemotePrefs.mode
        self.remoteMcpFixedHostnameInput = fixedRemotePrefs.fixedHostname
        self.remoteMcpFixedPortInput = String(fixedRemotePrefs.fixedLocalPort)
        self.remoteMcpAutoStartOnLaunch = fixedRemotePrefs.autoStartOnLaunch
        self.mcpPortInput = String(fixedRemotePrefs.fixedLocalPort)
        if let loadedRelay = try? PrismOfficialRelayIdentity.loadOrCreate(
            userDefaults: preferencesStore,
            keychainStore: keychainStore
        ) {
            self.officialRelayEndpointURL = loadedRelay.identity.publicMcpEndpointURL
        }

        self.storedMigrationSnapshot = self.migrationCoordinator.loadStoreSnapshot()
        refreshDefaultBrowserStatus()
        syncMcpServerStateFromController()
        syncRemoteMcpTunnelStateFromController()
        refreshCustomMcpTools()
        refreshKeychainStatuses()
        installCustomMcpToolsObserver()
        installRemoteMcpLiveObservers()
        installToolbarButtonsVisibilityObserver()
        installChromeExtensionsObserver()
    }

    // MARK: - Error Dismissal Actions

    public func dismissMigrationError() {
        migrationErrorMessage = nil
    }

    public func dismissSafariPermissionError() {
        activeSafariPermissionError = nil
    }

    public func dismissSecurityError() {
        securityErrorMessage = nil
    }

    public func dismissExtensionsError() {
        extensionsErrorMessage = nil
    }

    public func dismissAutofillError() {
        autofillErrorMessage = nil
    }

    public func dismissDownloadsError() {
        downloadsErrorMessage = nil
    }

    public func dismissKeyError() {
        keyErrorMessage = nil
    }

    public func dismissMcpError() {
        mcpErrorMessage = nil
    }

    // MARK: - Section 1: Get Started (.migration) Profile, Startup & Default Browser

    public func setProfileDisplayName(_ rawName: String) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? BrowserPreferencesStore.defaultProfileDisplayName : trimmed
        profileDisplayName = resolved
        browserPrefs.saveString(resolved, forKey: BrowserPreferencesStore.Keys.profileDisplayName)
        onUpdateActiveProfileAppearance?(resolved, nil)
        migrationStatusMessage = "個人設定檔名稱已更新為「\(resolved)」。"
    }

    public func setProfileAccentColorHex(_ hex: UInt32) {
        profileAccentColorHex = hex
        browserPrefs.saveUInt32(hex, forKey: BrowserPreferencesStore.Keys.profileAccentColorHex)
        onUpdateActiveProfileAppearance?(nil, hex)
        migrationStatusMessage = "個人設定檔代表色已更新。"
    }

    /// Synchronizes the Get Started profile name and accent color card from `BrowserProfileManager`
    /// without re-invoking `onUpdateActiveProfileAppearance`.
    public func syncActiveProfileAppearance(name: String, accentColorHex: UInt32) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? BrowserPreferencesStore.defaultProfileDisplayName : trimmed
        if profileDisplayName != resolved {
            profileDisplayName = resolved
            browserPrefs.saveString(resolved, forKey: BrowserPreferencesStore.Keys.profileDisplayName)
        }
        if profileAccentColorHex != accentColorHex {
            profileAccentColorHex = accentColorHex
            browserPrefs.saveUInt32(accentColorHex, forKey: BrowserPreferencesStore.Keys.profileAccentColorHex)
        }
    }

    public func openProfilesManagement() {
        onManageProfiles?()
    }

    public func triggerCreateProfile() {
        onCreateProfile?()
    }

    public func setStartupBehavior(_ behavior: StartupPageBehavior) {
        startupBehavior = behavior
        browserPrefs.saveStartupBehavior(behavior)
        BrowserPreferencesBroadcast.postStartupBehaviorChanged(
            behavior: behavior,
            specificURLs: startupSpecificURLs,
            center: notificationCenter
        )
        migrationStatusMessage = "啟動時行為已設為「\(behavior.displayName)」。"
    }

    /// Validates and normalizes `rawURL` through `AddressBarInputResolver` and appends it to `startupSpecificURLs`.
    @discardableResult
    public func addStartupSpecificURL(_ rawURL: String) -> Bool {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            migrationErrorMessage = "請輸入有效的網址（例如 https://github.com）。"
            return false
        }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("javascript:") || lower.hasPrefix("data:") || lower.hasPrefix("vbscript:") || lower.hasPrefix("file:") {
            migrationErrorMessage = "不支援此網址協定：\(trimmed)"
            return false
        }

        let resolved = AddressBarInputResolver.resolve(trimmed, searchEngine: defaultSearchEngine)
        let isValidStartupTarget: Bool = {
            if AddressBarInputResolver.isInternalPageURL(resolved) {
                return true
            }
            guard let url = URL(string: resolved),
                  let scheme = url.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  let host = url.host, !host.isEmpty
            else {
                return false
            }
            let wasExplicitURL = lower.hasPrefix("http://") || lower.hasPrefix("https://")
            let looksBareDomainOrLoopback = !trimmed.contains(where: \.isWhitespace)
                && (trimmed.contains(".") || lower.hasPrefix("localhost"))
            return wasExplicitURL || looksBareDomainOrLoopback
        }()

        guard isValidStartupTarget else {
            migrationErrorMessage = "無效的網址格式：\(trimmed)"
            return false
        }

        guard !startupSpecificURLs.contains(where: { $0.caseInsensitiveCompare(resolved) == .orderedSame }) else {
            draftStartupURL = ""
            migrationErrorMessage = nil
            migrationStatusMessage = "此啟動網頁已在清單中：\(resolved)"
            return true
        }

        startupSpecificURLs.append(resolved)
        browserPrefs.saveStringArray(startupSpecificURLs, forKey: BrowserPreferencesStore.Keys.startupSpecificURLs)
        BrowserPreferencesBroadcast.postStartupBehaviorChanged(
            behavior: startupBehavior,
            specificURLs: startupSpecificURLs,
            center: notificationCenter
        )
        draftStartupURL = ""
        migrationErrorMessage = nil
        migrationStatusMessage = "已新增啟動網頁：\(resolved)"
        return true
    }

    public func removeStartupSpecificURL(_ url: String) {
        startupSpecificURLs.removeAll { $0 == url }
        browserPrefs.saveStringArray(startupSpecificURLs, forKey: BrowserPreferencesStore.Keys.startupSpecificURLs)
        BrowserPreferencesBroadcast.postStartupBehaviorChanged(
            behavior: startupBehavior,
            specificURLs: startupSpecificURLs,
            center: notificationCenter
        )
        migrationStatusMessage = "已移除啟動網頁：\(url)"
    }

    /// Queries macOS Launch Services (`NSWorkspace`) to check whether Project Prism is the system default HTTPS handler.
    public func refreshDefaultBrowserStatus() {
        guard let probeURL = URL(string: "https://example.com"),
              let handlerURL = NSWorkspace.shared.urlForApplication(toOpen: probeURL)
        else {
            isDefaultWebBrowser = false
            return
        }
        let currentAppURL = Bundle.main.bundleURL.standardizedFileURL
        let currentBundleID = Bundle.main.bundleIdentifier
        let handlerBundleID = Bundle(url: handlerURL)?.bundleIdentifier

        if handlerURL.standardizedFileURL == currentAppURL {
            isDefaultWebBrowser = true
        } else if let currentBundleID, let handlerBundleID, !currentBundleID.isEmpty {
            isDefaultWebBrowser = currentBundleID == handlerBundleID
        } else {
            isDefaultWebBrowser = false
        }
    }

    /// Opens macOS System Settings -> Desktop & Dock where users choose the default web browser.
    @discardableResult
    public func openSystemDefaultBrowserSettings() -> Bool {
        refreshDefaultBrowserStatus()
        guard let settingsURL = URL(string: "x-apple.systempreferences:com.apple.Desktop-Settings.extension") else {
            defaultBrowserStatusMessage = "請前往「系統設定 → 桌面與 Dock」設定預設網頁瀏覽器。"
            return false
        }
        let opened = NSWorkspace.shared.open(settingsURL)
        defaultBrowserStatusMessage = opened
            ? "已開啟系統設定。"
            : "請手動前往「系統設定 → 桌面與 Dock」設定預設網頁瀏覽器。"
        return opened
    }

    /// Convenience alias covering Brave / Chrome / Arc / Safari local browser profile discovery.
    public func refreshDetectedBrowsers() {
        refreshMigrationProfiles()
    }

    // MARK: - Section 2: Appearance, Search Engine, Side Panel & Zoom Controls

    /// Updates the browser theme mode (`.system` / `.light` / `.dark`), applies immediately to `NSApp?.appearance`,
    /// persists to `UserDefaults`, and broadcasts to all open windows.
    public func setThemeMode(_ mode: BrowserThemeMode) {
        themeMode = mode
        browserPrefs.saveThemeMode(mode)
        mode.applyToApplication()
        BrowserPreferencesBroadcast.postThemeModeChanged(mode, center: notificationCenter)
        appearanceStatusMessage = "外觀主題已切換為「\(mode.displayName)」。"
    }

    /// Updates default page zoom percentage (`25%` to `500%` Brave scale) and broadcasts across windows.
    public func setDefaultPageZoomPercent(_ percent: Int) {
        let resolved = BrowserPreferencesStore.supportedZoomPercents.contains(percent)
            ? percent
            : BrowserPreferencesStore.defaultPageZoomPercent
        defaultPageZoomPercent = resolved
        browserPrefs.saveInt(resolved, forKey: BrowserPreferencesStore.Keys.defaultPageZoomPercent)
        syncSharedTypographyScaleIfDefaultChannel(defaultPageZoomPercent: resolved)
        BrowserPreferencesBroadcast.postDefaultZoomChanged(
            zoomPercent: resolved,
            fontSizePt: defaultFontSizePt,
            fontSizePreset: fontSizePreset,
            center: notificationCenter
        )
        appearanceStatusMessage = "預設網頁縮放比例已設為 \(resolved)%。"
    }

    /// Updates default webpage font size preset (`極小` / `小` / `中` / `大` / `極大`),
    /// keeps `defaultFontSizePt` synchronized, persists, and broadcasts across windows.
    public func setFontSizePreset(_ preset: FontSizePreset) {
        fontSizePreset = preset
        defaultFontSizePt = preset.pointSize
        browserPrefs.saveFontSizePreset(preset)
        syncSharedTypographyScaleIfDefaultChannel(
            fontSizePreset: preset,
            defaultFontSizePt: defaultFontSizePt
        )
        BrowserPreferencesBroadcast.postDefaultZoomChanged(
            zoomPercent: defaultPageZoomPercent,
            fontSizePt: defaultFontSizePt,
            fontSizePreset: preset,
            center: notificationCenter
        )
        appearanceStatusMessage = "字型大小已設為「\(preset.displayName)」。"
    }

    /// Updates default webpage font size in points and synchronizes `fontSizePreset`.
    public func setDefaultFontSizePt(_ sizePt: Int) {
        let resolved = BrowserPreferencesStore.supportedFontSizesPt.contains(sizePt)
            ? sizePt
            : BrowserPreferencesStore.defaultFontSizePt
        defaultFontSizePt = resolved
        fontSizePreset = FontSizePreset.nearest(forPointSize: resolved)
        browserPrefs.saveInt(resolved, forKey: BrowserPreferencesStore.Keys.defaultFontSizePt)
        browserPrefs.saveString(fontSizePreset.rawValue, forKey: BrowserPreferencesStore.Keys.fontSizePreset)
        syncSharedTypographyScaleIfDefaultChannel(
            fontSizePreset: fontSizePreset,
            defaultFontSizePt: resolved
        )
        BrowserPreferencesBroadcast.postDefaultZoomChanged(
            zoomPercent: defaultPageZoomPercent,
            fontSizePt: resolved,
            fontSizePreset: fontSizePreset,
            center: notificationCenter
        )
        appearanceStatusMessage = "預設字型大小已設為 \(resolved) pt。"
    }

    private func syncSharedTypographyScaleIfDefaultChannel(
        fontSizePreset: FontSizePreset? = nil,
        defaultFontSizePt: Int? = nil,
        minimumFontSizePt: Int? = nil,
        defaultFontFamily: DefaultFontFamily? = nil,
        defaultPageZoomPercent: Int? = nil
    ) {
        guard notificationCenter === NotificationCenter.default
            || preferencesStore === UserDefaults.standard
        else {
            return
        }
        BrowserInterfaceTypographyScale.shared.apply(
            fontSizePreset: fontSizePreset,
            defaultFontSizePt: defaultFontSizePt,
            minimumFontSizePt: minimumFontSizePt,
            defaultFontFamily: defaultFontFamily,
            defaultPageZoomPercent: defaultPageZoomPercent
        )
    }

    /// Updates the legacy default Omnibox search engine (`Google` / `DuckDuckGo` / `Bing`),
    /// synchronizes `selectedSearchEngine`, persists, and broadcasts across all windows.
    public func setDefaultSearchEngine(_ engine: SearchEnginePreference) {
        defaultSearchEngine = engine
        let extended = ExtendedSearchEngine(legacy: engine)
        selectedSearchEngine = extended
        engine.save(to: preferencesStore)
        browserPrefs.saveDefaultExtendedSearchEngine(extended)
        SearchEnginePreferenceBroadcast.postDidChange(engine, center: notificationCenter)
        BrowserPreferencesBroadcast.postSearchEnginesChanged(
            defaultEngine: selectedSearchEngine,
            privateEngine: selectedPrivateSearchEngine,
            center: notificationCenter
        )
        appearanceStatusMessage = "一般視窗預設搜尋引擎已切換為 \(engine.displayName)。"
    }

    /// Updates the legacy Private Window search engine and synchronizes `selectedPrivateSearchEngine`.
    public func setPrivateWindowSearchEngine(_ engine: SearchEnginePreference) {
        privateWindowSearchEngine = engine
        let extended = ExtendedSearchEngine(legacy: engine)
        selectedPrivateSearchEngine = extended
        browserPrefs.savePrivateWindowSearchEngine(engine)
        browserPrefs.savePrivateExtendedSearchEngine(extended)
        BrowserPreferencesBroadcast.postSearchEnginesChanged(
            defaultEngine: selectedSearchEngine,
            privateEngine: selectedPrivateSearchEngine,
            center: notificationCenter
        )
        appearanceStatusMessage = "無痕視窗預設搜尋引擎已切換為 \(engine.displayName)。"
    }

    /// Updates the full 8-engine normal window default search engine, persisting and broadcasting live.
    public func setSelectedSearchEngine(_ engine: ExtendedSearchEngine) {
        selectedSearchEngine = engine
        browserPrefs.saveDefaultExtendedSearchEngine(engine)
        if let legacy = engine.legacyPreference {
            defaultSearchEngine = legacy
            legacy.save(to: preferencesStore)
            SearchEnginePreferenceBroadcast.postDidChange(legacy, center: notificationCenter)
        }
        BrowserPreferencesBroadcast.postSearchEnginesChanged(
            defaultEngine: selectedSearchEngine,
            privateEngine: selectedPrivateSearchEngine,
            center: notificationCenter
        )
        appearanceStatusMessage = "一般視窗預設搜尋引擎已切換為 \(engine.displayName)。"
    }

    /// Updates the full 8-engine private window default search engine, persisting and broadcasting live.
    public func setSelectedPrivateSearchEngine(_ engine: ExtendedSearchEngine) {
        selectedPrivateSearchEngine = engine
        browserPrefs.savePrivateExtendedSearchEngine(engine)
        if let legacy = engine.legacyPreference {
            privateWindowSearchEngine = legacy
            browserPrefs.savePrivateWindowSearchEngine(legacy)
        }
        BrowserPreferencesBroadcast.postSearchEnginesChanged(
            defaultEngine: selectedSearchEngine,
            privateEngine: selectedPrivateSearchEngine,
            center: notificationCenter
        )
        appearanceStatusMessage = "無痕視窗預設搜尋引擎已切換為 \(engine.displayName)。"
    }

    /// Updates the Bookmarks Bar visibility mode and broadcasts across all open windows.
    public func setBookmarksBarDisplayMode(_ mode: BookmarksBarDisplayMode) {
        bookmarksBarDisplayMode = mode
        preferencesStore?.set(mode.rawValue, forKey: Self.bookmarksBarDisplayModeDefaultsKey)
        BraveAppearanceBroadcast.postBookmarksBarDisplayModeChanged(mode, center: notificationCenter)
        appearanceStatusMessage = "書籤列顯示模式已設為「\(mode.displayName)」。"
    }

    /// Toggles visibility of the Tab Search button in the tab strip.
    public func setShowTabSearchButton(_ enabled: Bool) {
        showTabSearchButton = enabled
        preferencesStore?.set(enabled, forKey: Self.showTabSearchButtonDefaultsKey)
        BraveAppearanceBroadcast.postShowTabSearchButtonChanged(enabled, center: notificationCenter)
        appearanceStatusMessage = enabled ? "已顯示分頁搜尋按鈕。" : "已隱藏分頁搜尋按鈕。"
    }

    /// Toggles visibility of the Home button in the unified toolbar.
    public func setShowHomeButton(_ enabled: Bool) {
        showHomeButton = enabled
        preferencesStore?.set(enabled, forKey: Self.showHomeButtonDefaultsKey)
        BraveAppearanceBroadcast.postShowHomeButtonChanged(enabled, center: notificationCenter)
        appearanceStatusMessage = enabled ? "已顯示首頁按鈕。" : "已隱藏首頁按鈕。"
    }

    /// Toggles visibility of the AI Toolbox button in the unified toolbar.
    public func setShowAiToolboxButton(_ enabled: Bool) {
        showAiToolboxButton = enabled
        browserPrefs.saveShowAiToolboxButton(enabled)
        BrowserPreferencesBroadcast.postToolbarButtonsVisibilityChanged(
            showAiToolboxButton: showAiToolboxButton,
            showWorkflowRecorderButton: showWorkflowRecorderButton,
            center: notificationCenter
        )
    }

    /// Toggles visibility of the Workflow Recorder button in the unified toolbar.
    public func setShowWorkflowRecorderButton(_ enabled: Bool) {
        showWorkflowRecorderButton = enabled
        browserPrefs.saveShowWorkflowRecorderButton(enabled)
        BrowserPreferencesBroadcast.postToolbarButtonsVisibilityChanged(
            showAiToolboxButton: showAiToolboxButton,
            showWorkflowRecorderButton: showWorkflowRecorderButton,
            center: notificationCenter
        )
    }

    private func installToolbarButtonsVisibilityObserver() {
        let token = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeToolbarButtonsVisibilityNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            let aiVisible = note.userInfo?[BrowserPreferencesBroadcast.showAiToolboxButtonUserInfoKey] as? Bool
            let recorderVisible = note.userInfo?[BrowserPreferencesBroadcast.showWorkflowRecorderButtonUserInfoKey] as? Bool
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.applyExternalToolbarButtonsVisibility(
                        showAiToolboxButton: aiVisible,
                        showWorkflowRecorderButton: recorderVisible
                    )
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.applyExternalToolbarButtonsVisibility(
                        showAiToolboxButton: aiVisible,
                        showWorkflowRecorderButton: recorderVisible
                    )
                }
            }
        }
        preferencesObserverBox.add(token)
    }

    private func applyExternalToolbarButtonsVisibility(
        showAiToolboxButton aiVisible: Bool?,
        showWorkflowRecorderButton recorderVisible: Bool?
    ) {
        if let aiVisible, showAiToolboxButton != aiVisible {
            showAiToolboxButton = aiVisible
        }
        if let recorderVisible, showWorkflowRecorderButton != recorderVisible {
            showWorkflowRecorderButton = recorderVisible
        }
    }

    /// Updates whether the Home button opens the New Tab page or a custom URL.
    public func setHomeButtonDestination(_ destination: HomeButtonDestination) {
        homeButtonDestination = destination
        browserPrefs.saveHomeButtonDestination(destination)
        BrowserPreferencesBroadcast.postHomeButtonDestinationChanged(
            destination: destination,
            customURL: homeButtonCustomURL,
            center: notificationCenter
        )
    }

    /// Validates and persists a custom Home button URL.
    @discardableResult
    public func setHomeButtonCustomURL(_ rawURL: String) -> Bool {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            homeButtonCustomURL = ""
            browserPrefs.saveString("", forKey: BrowserPreferencesStore.Keys.homeButtonCustomURL)
            BrowserPreferencesBroadcast.postHomeButtonDestinationChanged(
                destination: homeButtonDestination,
                customURL: "",
                center: notificationCenter
            )
            return true
        }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("javascript:") || lower.hasPrefix("data:") || lower.hasPrefix("vbscript:") || lower.hasPrefix("file:") {
            return false
        }
        let resolved = AddressBarInputResolver.resolve(trimmed, searchEngine: defaultSearchEngine)
        homeButtonCustomURL = resolved
        browserPrefs.saveString(resolved, forKey: BrowserPreferencesStore.Keys.homeButtonCustomURL)
        BrowserPreferencesBroadcast.postHomeButtonDestinationChanged(
            destination: homeButtonDestination,
            customURL: resolved,
            center: notificationCenter
        )
        return true
    }

    /// Toggles Omnibox autocomplete suggestions.
    public func setShowOmniboxSuggestions(_ enabled: Bool) {
        showOmniboxSuggestions = enabled
        preferencesStore?.set(enabled, forKey: Self.showOmniboxSuggestionsDefaultsKey)
        BraveAppearanceBroadcast.postShowOmniboxSuggestionsChanged(enabled, center: notificationCenter)
        appearanceStatusMessage = enabled ? "已開啟網址列建議。" : "已關閉網址列建議。"
    }

    /// Updates sidebar display behavior (`總是顯示` / `滑鼠移入顯示` / `永不顯示`) and synchronizes `isSidePanelEnabled`.
    public func setSidePanelDisplayBehavior(_ behavior: SidePanelDisplayBehavior) {
        sidePanelDisplayBehavior = behavior
        browserPrefs.saveSidePanelDisplayBehavior(behavior)
        let enabled = behavior != .never
        if isSidePanelEnabled != enabled {
            isSidePanelEnabled = enabled
            preferencesStore?.set(enabled, forKey: Self.sidePanelEnabledDefaultsKey)
            SidePanelPreferencesBroadcast.postFeatureEnabledChanged(enabled, center: notificationCenter)
        }
        BrowserPreferencesBroadcast.postSidePanelPreferencesChanged(
            displayBehavior: behavior,
            position: sidePanelPosition,
            center: notificationCenter
        )
    }

    /// Updates sidebar horizontal edge position (`右側` / `左側`).
    public func setSidePanelPosition(_ position: SidePanelPosition) {
        sidePanelPosition = position
        browserPrefs.saveSidePanelPosition(position)
        BrowserPreferencesBroadcast.postSidePanelPreferencesChanged(
            displayBehavior: sidePanelDisplayBehavior,
            position: position,
            center: notificationCenter
        )
    }

    /// Master toggle for the Side Panel across all open windows.
    /// Turning this off immediately broadcasts physical CEF teardown (zero retained RAM).
    public func setSidePanelEnabled(_ enabled: Bool) {
        isSidePanelEnabled = enabled
        sidePanelDisplayBehavior = enabled
            ? (sidePanelDisplayBehavior == .never ? .always : sidePanelDisplayBehavior)
            : .never
        preferencesStore?.set(enabled, forKey: Self.sidePanelEnabledDefaultsKey)
        browserPrefs.saveSidePanelDisplayBehavior(sidePanelDisplayBehavior)
        SidePanelPreferencesBroadcast.postFeatureEnabledChanged(enabled, center: notificationCenter)
        BrowserPreferencesBroadcast.postSidePanelPreferencesChanged(
            displayBehavior: sidePanelDisplayBehavior,
            position: sidePanelPosition,
            center: notificationCenter
        )
        appearanceStatusMessage = enabled ? "已啟用側邊欄。" : "已停用側邊欄。"
    }

    /// Updates the default `Allow AI Read` permission for `@sidepanel` across all open windows.
    public func setDefaultSidePanelAiReadEnabled(_ enabled: Bool) {
        defaultSidePanelAiReadEnabled = enabled
        preferencesStore?.set(enabled, forKey: Self.sidePanelDefaultAiReadDefaultsKey)
        SidePanelPreferencesBroadcast.postDefaultAiReadChanged(enabled, center: notificationCenter)
        appearanceStatusMessage = enabled ? "已允許 AI 讀取側邊欄。" : "已停用 AI 讀取側邊欄。"
    }

    // MARK: - Section 3: Content (.content) Controls

    public func setNewTabUseAuroraBackground(_ enabled: Bool) {
        newTabUseAuroraBackground = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.newTabUseAuroraBackground)
        postContentPreferencesBroadcast()
        contentStatusMessage = enabled ? "已顯示背景。" : "已隱藏背景。"
    }

    public func setNewTabShowStatsCard(_ enabled: Bool) {
        newTabShowStatsCard = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.newTabShowStatsCard)
        postContentPreferencesBroadcast()
        contentStatusMessage = enabled ? "已顯示統計資訊。" : "已隱藏統計資訊。"
    }

    public func setNewTabShowQuickAccessCard(_ enabled: Bool) {
        newTabShowQuickAccessCard = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.newTabShowQuickAccessCard)
        postContentPreferencesBroadcast()
        contentStatusMessage = enabled ? "已顯示快速存取。" : "已隱藏快速存取。"
    }

    public func setDefaultFontFamily(_ family: DefaultFontFamily) {
        defaultFontFamily = family
        browserPrefs.saveDefaultFontFamily(family)
        syncSharedTypographyScaleIfDefaultChannel(defaultFontFamily: family)
        postContentPreferencesBroadcast()
    }

    public func setMediaAutoplayPolicy(_ policy: MediaAutoplayPolicy) {
        mediaAutoplayPolicy = policy
        browserPrefs.saveMediaAutoplayPolicy(policy)
        postContentPreferencesBroadcast()
        contentStatusMessage = "自動播放政策已設為「\(policy.displayName)」。"
    }

    public func setPdfViewingMode(_ mode: PdfViewingMode) {
        pdfViewingMode = mode
        builtInPdfViewerEnabled = (mode == .openInBrowser)
        browserPrefs.savePdfViewingMode(mode)
        postContentPreferencesBroadcast()
    }

    public func setYoutubeLive4xGuardEnabled(_ enabled: Bool) {
        youtubeLive4xGuardEnabled = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.youtubeLive4xGuardEnabled)
        postContentPreferencesBroadcast()
    }

    public func setAutoReaderModeEnabled(_ enabled: Bool) {
        autoReaderModeEnabled = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.autoReaderModeEnabled)
        postContentPreferencesBroadcast()
    }

    public func setLocationPermission(_ policy: SitePermissionPolicy) {
        locationPermission = policy
        browserPrefs.saveSitePermission(policy, forKey: BrowserPreferencesStore.Keys.sitePermissionLocation)
        postSitePermissionsBroadcast()
    }

    public func setCameraPermission(_ policy: SitePermissionPolicy) {
        cameraPermission = policy
        browserPrefs.saveSitePermission(policy, forKey: BrowserPreferencesStore.Keys.sitePermissionCamera)
        postSitePermissionsBroadcast()
    }

    public func setMicrophonePermission(_ policy: SitePermissionPolicy) {
        microphonePermission = policy
        browserPrefs.saveSitePermission(policy, forKey: BrowserPreferencesStore.Keys.sitePermissionMicrophone)
        postSitePermissionsBroadcast()
    }

    public func setNotificationsPermission(_ policy: SitePermissionPolicy) {
        notificationsPermission = policy
        browserPrefs.saveSitePermission(policy, forKey: BrowserPreferencesStore.Keys.sitePermissionNotifications)
        postSitePermissionsBroadcast()
    }

    public func setClipboardPermission(_ policy: SitePermissionPolicy) {
        clipboardPermission = policy
        browserPrefs.saveSitePermission(policy, forKey: BrowserPreferencesStore.Keys.sitePermissionClipboard)
        postSitePermissionsBroadcast()
    }

    private func postContentPreferencesBroadcast() {
        BrowserPreferencesBroadcast.postContentPreferencesChanged(
            newTabUseAuroraBackground: newTabUseAuroraBackground,
            newTabShowStatsCard: newTabShowStatsCard,
            newTabShowQuickAccessCard: newTabShowQuickAccessCard,
            mediaAutoplayPolicy: mediaAutoplayPolicy,
            youtubeLive4xGuardEnabled: youtubeLive4xGuardEnabled,
            autoReaderModeEnabled: autoReaderModeEnabled,
            defaultFontFamily: defaultFontFamily,
            pdfViewingMode: pdfViewingMode,
            center: notificationCenter
        )
    }

    private func postSitePermissionsBroadcast() {
        BrowserPreferencesBroadcast.postSitePermissionsChanged(
            location: locationPermission,
            camera: cameraPermission,
            microphone: microphonePermission,
            notifications: notificationsPermission,
            clipboard: clipboardPermission,
            center: notificationCenter
        )
    }

    // MARK: - Section 4: Shields (.shields) Defaults

    /// Toggles the blocked-item badge on the Prism Shields icon in the address bar.
    public func setShowShieldsBlockedCount(_ enabled: Bool) {
        showShieldsBlockedCount = enabled
        preferencesStore?.set(enabled, forKey: Self.showShieldsBlockedCountDefaultsKey)
        BraveAppearanceBroadcast.postShowShieldsBlockedCountChanged(enabled, center: notificationCenter)
        shieldsStatusMessage = enabled ? "已顯示封鎖計數。" : "已隱藏封鎖計數。"
    }

    /// Updates the global default Shields blocking level (`.paused`, `.standard`, `.aggressive`).
    public func setDefaultShieldLevel(_ level: ShieldMode) {
        defaultShieldLevel = level
        preferencesStore?.set(
            BraveAppearanceBroadcast.storageValue(for: level),
            forKey: Self.defaultShieldLevelDefaultsKey
        )
        BraveAppearanceBroadcast.postDefaultShieldLevelChanged(level, center: notificationCenter)
        shieldsStatusMessage = "追蹤器與廣告封鎖已設為「\(Self.displayName(for: level))」。"
    }

    /// Updates 3-tier HTTPS upgrade level (`停用` / `標準` / `嚴格`) and synchronizes legacy `upgradeHttpsEnabled`.
    public func setHttpsUpgradeLevel(_ level: HttpsUpgradeLevel) {
        httpsUpgradeLevel = level
        upgradeHttpsEnabled = level.isEnabled
        browserPrefs.saveHttpsUpgradeLevel(level)
        preferencesStore?.set(level.isEnabled, forKey: Self.upgradeHttpsEnabledDefaultsKey)
        postShieldsPreferencesBroadcast()
    }

    /// Legacy boolean setter kept for backwards compatibility; maps to `.standard` / `.disabled`.
    public func setUpgradeHttpsEnabled(_ enabled: Bool) {
        setHttpsUpgradeLevel(enabled ? .standard : .disabled)
    }

    /// Updates 3-tier fingerprinting blocking level (`停用` / `標準` / `嚴格`) and synchronizes legacy flag.
    public func setFingerprintingBlockingLevel(_ level: FingerprintingBlockingLevel) {
        fingerprintingBlockingLevel = level
        blockFingerprintingEnabled = level.isEnabled
        browserPrefs.saveFingerprintingBlockingLevel(level)
        preferencesStore?.set(level.isEnabled, forKey: Self.blockFingerprintingEnabledDefaultsKey)
        postShieldsPreferencesBroadcast()
    }

    /// Legacy boolean setter kept for backwards compatibility; maps to `.standard` / `.disabled`.
    public func setBlockFingerprintingEnabled(_ enabled: Bool) {
        setFingerprintingBlockingLevel(enabled ? .standard : .disabled)
    }

    /// Updates the default Cookie blocking policy string.
    public func setCookieBlockingLevel(_ level: String) {
        let normalized = Self.normalizeCookieBlockingLevel(level)
        cookieBlockingLevel = normalized
        preferencesStore?.set(normalized, forKey: Self.cookieBlockingLevelDefaultsKey)
        let shouldBlockThirdParty = (normalized != "允許全部")
        if blockThirdPartyCookies != shouldBlockThirdParty {
            blockThirdPartyCookies = shouldBlockThirdParty
            browserPrefs.saveBool(shouldBlockThirdParty, forKey: PrivacyAndClearDataApplier.Keys.blockThirdPartyCookies)
        }
        postShieldsPreferencesBroadcast()
        postPrivacyPreferencesBroadcast()
        shieldsStatusMessage = "Cookie 封鎖已設為「\(normalized)」。"
    }

    /// Toggles global default script blocking.
    public func setBlockScriptsByDefault(_ enabled: Bool) {
        blockScriptsByDefault = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.blockScriptsByDefault)
        postShieldsPreferencesBroadcast()
    }

    /// Toggles blocking of third-party social media embeds and login widgets.
    public func setBlockSocialEmbeds(_ enabled: Bool) {
        blockSocialEmbeds = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.blockSocialEmbeds)
        postShieldsPreferencesBroadcast()
    }

    private func postShieldsPreferencesBroadcast() {
        BrowserPreferencesBroadcast.postShieldsPreferencesChanged(
            httpsUpgradeLevel: httpsUpgradeLevel,
            fingerprintingBlockingLevel: fingerprintingBlockingLevel,
            cookieBlockingLevel: cookieBlockingLevel,
            blockScriptsByDefault: blockScriptsByDefault,
            blockSocialEmbeds: blockSocialEmbeds,
            center: notificationCenter
        )
    }

    private static func normalizeCookieBlockingLevel(_ raw: String) -> String {
        switch raw {
        case "封鎖第三方 Cookie", "僅封鎖跨網站":
            return "僅封鎖跨網站"
        case "封鎖所有 Cookie", "封鎖全部":
            return "封鎖全部"
        case "允許所有 Cookie", "允許全部":
            return "允許全部"
        default:
            return "僅封鎖跨網站"
        }
    }

    // MARK: - Section 5: Privacy, Clear Browsing Data & Security Expert Mode (.security)

    public func setSendDoNotTrackHeader(_ enabled: Bool) {
        sendDoNotTrackHeader = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.sendDoNotTrackHeader)
        postPrivacyPreferencesBroadcast()
    }

    public func setGlobalPrivacyControlEnabled(_ enabled: Bool) {
        globalPrivacyControlEnabled = enabled
        browserPrefs.saveBool(enabled, forKey: PrivacyAndClearDataApplier.Keys.globalPrivacyControl)
        postPrivacyPreferencesBroadcast()
    }

    public func setBlockThirdPartyCookies(_ enabled: Bool) {
        blockThirdPartyCookies = enabled
        browserPrefs.saveBool(enabled, forKey: PrivacyAndClearDataApplier.Keys.blockThirdPartyCookies)
        postPrivacyPreferencesBroadcast()
    }

    public func setClearBrowsingDataOnExit(_ enabled: Bool) {
        clearBrowsingDataOnExit = enabled
        browserPrefs.saveBool(enabled, forKey: PrivacyAndClearDataApplier.Keys.clearBrowsingDataOnExit)
        postPrivacyPreferencesBroadcast()
    }

    public func setSafeBrowsingLevel(_ level: SafeBrowsingLevel) {
        safeBrowsingLevel = level
        safeBrowsingProtectionEnabled = level.isEnabled
        browserPrefs.saveSafeBrowsingLevel(level)
        postPrivacyPreferencesBroadcast()
    }

    public func setSafeBrowsingProtectionEnabled(_ enabled: Bool) {
        setSafeBrowsingLevel(enabled ? .standard : .none)
    }

    public func setDnsOverHttpsProvider(_ provider: DnsOverHttpsProvider) {
        dnsOverHttpsProvider = provider
        browserPrefs.saveDnsOverHttpsProvider(provider)
        postPrivacyPreferencesBroadcast()
    }

    private func postPrivacyPreferencesBroadcast() {
        var info: [String: Any] = [
            BrowserPreferencesBroadcast.safeBrowsingLevelUserInfoKey: safeBrowsingLevel.rawValue,
            BrowserPreferencesBroadcast.dnsOverHttpsProviderUserInfoKey: dnsOverHttpsProvider.rawValue,
            BrowserPreferencesBroadcast.sendDoNotTrackHeaderUserInfoKey: sendDoNotTrackHeader,
            PrivacyAndClearDataApplier.NotificationKeys.sendDoNotTrack: sendDoNotTrackHeader,
            PrivacyAndClearDataApplier.NotificationKeys.dnsOverHttpsEnabled: true,
            PrivacyAndClearDataApplier.NotificationKeys.globalPrivacyControl: globalPrivacyControlEnabled,
            PrivacyAndClearDataApplier.NotificationKeys.blockThirdPartyCookies: blockThirdPartyCookies,
            PrivacyAndClearDataApplier.NotificationKeys.clearBrowsingDataOnExit: clearBrowsingDataOnExit,
        ]
        if let endpoint = dnsOverHttpsProvider.endpointURL {
            info[BrowserPreferencesBroadcast.dnsOverHttpsEndpointUserInfoKey] = endpoint
        }
        notificationCenter.post(
            name: BrowserPreferencesBroadcast.didChangePrivacyPreferencesNotification,
            object: nil,
            userInfo: info
        )
    }

    /// Executes a real local browsing data cleanup (or delegates to an injected `BrowserWindowController` hook
    /// that also clears CEF Cookies & Cache), while preserving bookmarks intact.
    @discardableResult
    public func performClearBrowsingData(_ customOptions: ClearBrowsingDataOptions? = nil) -> ClearBrowsingDataOutcome {
        let options = customOptions ?? clearBrowsingDataOptions
        guard options.clearHistory || options.clearCookies || options.clearCache || options.clearDownloadHistory else {
            securityErrorMessage = "請至少勾選一項要清除的資料類別。"
            return ClearBrowsingDataOutcome(
                clearedHistoryCount: 0,
                clearedCookies: false,
                clearedCache: false,
                clearedDownloadHistory: false
            )
        }

        securityErrorMessage = nil
        var clearedDownloads = false
        if options.clearDownloadHistory {
            onClearDownloadHistory?()
            clearedDownloads = true
        }

        let outcome: ClearBrowsingDataOutcome
        if let handler = onPerformClearBrowsingData {
            let delegated = handler(options)
            outcome = ClearBrowsingDataOutcome(
                clearedHistoryCount: delegated.clearedHistoryCount,
                clearedCookies: delegated.clearedCookies,
                clearedCache: delegated.clearedCache,
                clearedDownloadHistory: delegated.clearedDownloadHistory || clearedDownloads
            )
            storedMigrationSnapshot = migrationCoordinator.loadStoreSnapshot()
        } else {
            let clearedHistory = clearLocalHistoryPreservingBookmarks(
                timeRangeHours: options.timeRangeHours,
                enabled: options.clearHistory
            )
            outcome = ClearBrowsingDataOutcome(
                clearedHistoryCount: clearedHistory,
                clearedCookies: false,
                clearedCache: false,
                clearedDownloadHistory: clearedDownloads
            )
        }

        BrowserPreferencesBroadcast.postClearBrowsingDataRequested(options, center: notificationCenter)
        lastClearBrowsingDataStatus = "已清除所選瀏覽資料（\(options.timeRangeDisplayName)）。"
        return outcome
    }

    private func clearLocalHistoryPreservingBookmarks(timeRangeHours: Int?, enabled: Bool) -> Int {
        guard enabled else { return 0 }
        let snapshot = migrationCoordinator.loadStoreSnapshot()
        guard !snapshot.history.isEmpty else { return 0 }

        let remainingHistory: [ImportedHistoryEntry]
        if let hours = timeRangeHours {
            let cutoff = Date().addingTimeInterval(-TimeInterval(max(1, hours)) * 3600)
            remainingHistory = snapshot.history.filter { entry in
                guard let visitedAt = entry.lastVisitedAt else {
                    return true
                }
                return visitedAt < cutoff
            }
        } else {
            remainingHistory = []
        }

        let removedCount = snapshot.history.count - remainingHistory.count
        guard removedCount > 0 else { return 0 }

        do {
            try migrationCoordinator.store.removeAll()
            if !snapshot.bookmarks.isEmpty || !remainingHistory.isEmpty {
                _ = try migrationCoordinator.store.merge(
                    bookmarks: snapshot.bookmarks,
                    history: remainingHistory
                )
            }
            storedMigrationSnapshot = migrationCoordinator.loadStoreSnapshot()
            BookmarkHistoryBroadcast.postDidChange(center: notificationCenter)
            return removedCount
        } catch {
            securityErrorMessage = "清除瀏覽紀錄失敗：\(error.localizedDescription)"
            return 0
        }
    }

    public func refreshSecurityPolicy() {
        let wasGlobalZeroAiDisabled = !activePolicy.zeroAiDomainsEnabled
        let latest = coreService.getSecurityPolicy()
        activePolicy = latest
        draftPolicy = latest
        // When auto-revert (timer expiry or window close) restores global Zero-AI back to ON,
        // automatically re-enable Ora AI's Zero-AI switch as well so all defenses stay synchronized.
        if wasGlobalZeroAiDisabled && latest.zeroAiDomainsEnabled && !oraAIConfigStore.settings.respectZeroAIDomains {
            oraAIConfigStore.setRespectZeroAIDomains(true)
        }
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
    ///
    /// Dual Zero-AI Security Test Mode coordination:
    /// - When turning global Zero-AI OFF while Ora AI Zero-AI is already OFF, Touch ID approval
    ///   automatically suspends relaxable guards (`ExpertAutoApprove`, Taint Tracking OFF, maxSteps 100)
    ///   so authorized security engineers can run full end-to-end tests (while preserving `Esc` takeover,
    ///   `GUARD RELAXED` badge, auto-revert, and append-only Audit Log).
    /// - When turning global Zero-AI back ON after Dual Zero-AI bypass, ALL security defenses
    ///   (global + Ora AI Zero-AI, `Strict` Red-Tier NSPanel, Taint Tracking, default step budget,
    ///   and remote MCP fail-closed confirmation) are automatically restored immediately.
    @discardableResult
    public func applySecurityPolicy(
        _ proposed: SecurityPolicyConfig? = nil,
        reason: String = "請驗證身分以修改安全設定"
    ) async -> Bool {
        let previousPolicy = coreService.getSecurityPolicy()
        let oraRespectsZeroAI = oraAIConfigStore.settings.respectZeroAIDomains
        let requestedConfig = proposed ?? draftPolicy

        let wasBothZeroAiOff = !previousPolicy.zeroAiDomainsEnabled && !oraRespectsZeroAI
        let enteringDualZeroAiBypass = !requestedConfig.zeroAiDomainsEnabled
            && !oraRespectsZeroAI
            && previousPolicy.zeroAiDomainsEnabled
        let exitingDualZeroAiBypass = wasBothZeroAiOff && requestedConfig.zeroAiDomainsEnabled

        let effectiveConfig: SecurityPolicyConfig
        let effectiveReason: String
        if enteringDualZeroAiBypass {
            effectiveConfig = SecurityPolicyConfig(
                zeroAiDomainsEnabled: false,
                userAllowlistDomains: requestedConfig.userAllowlistDomains,
                redActionPolicy: .expertAutoApprove,
                crossPaneTaintTrackingEnabled: false,
                maxAgentSteps: SecurityPolicyConfig.maxExpertAgentSteps,
                autoRevertMinutes: requestedConfig.autoRevertMinutes,
                autoRevertOnWindowClose: requestedConfig.autoRevertOnWindowClose
            )
            effectiveReason = reason == "請驗證身分以修改安全設定"
                ? "驗證身分以關閉雙 Zero-AI 並進入安全測試模式（將暫時放寬高風險確認與跨源防線）"
                : reason
        } else if exitingDualZeroAiBypass {
            effectiveConfig = SecurityPolicyConfig(
                zeroAiDomainsEnabled: true,
                userAllowlistDomains: requestedConfig.userAllowlistDomains,
                redActionPolicy: .strict,
                crossPaneTaintTrackingEnabled: true,
                maxAgentSteps: SecurityPolicyConfig.defaultMaxAgentSteps,
                autoRevertMinutes: SecurityPolicyConfig.defaultAutoRevertMinutes,
                autoRevertOnWindowClose: true
            )
            effectiveReason = reason
        } else {
            effectiveConfig = requestedConfig
            effectiveReason = reason
        }

        isAuthenticating = true
        securityErrorMessage = nil
        securityStatusMessage = nil
        defer { isAuthenticating = false }

        do {
            if exitingDualZeroAiBypass && effectiveConfig == .safeDefault {
                // Tightening back to canonical Safe-by-Default restores all guards immediately without friction.
                coreService.revertToSafeDefaultSecurityPolicy()
            } else {
                try await coreService.updateSecurityPolicyWithHumanAuth(
                    config: effectiveConfig,
                    authGate: authGate,
                    reason: effectiveReason
                )
            }

            if exitingDualZeroAiBypass && !oraAIConfigStore.settings.respectZeroAIDomains {
                oraAIConfigStore.setRespectZeroAIDomains(true)
            }

            let applied = coreService.getSecurityPolicy()
            activePolicy = applied
            draftPolicy = applied
            if exitingDualZeroAiBypass {
                securityStatusMessage = "已重新開啟 Zero-AI，所有安全防線已自動恢復。"
            } else if Self.isDualZeroAiSecurityTestBypassActive(
                policy: applied,
                oraRespectsZeroAI: oraAIConfigStore.settings.respectZeroAIDomains
            ) {
                securityStatusMessage = "安全測試模式已啟用（雙 Zero-AI 已關閉，已暫時解除防線並啟用本機稽核日誌）。"
            } else {
                securityStatusMessage = applied.isGuardRelaxed ? "已套用專家安全策略。" : "安全策略已更新。"
            }
            SecurityPolicyBroadcast.postDidChange(center: notificationCenter)
            return true
        } catch {
            // Revert draft to the authoritative policy so UI never shows unapplied relaxations.
            let authoritative = coreService.getSecurityPolicy()
            activePolicy = authoritative
            draftPolicy = authoritative
            securityErrorMessage = error.localizedDescription
            SecurityPolicyBroadcast.postDidChange(center: notificationCenter)
            return false
        }
    }

    /// Coordinates the Ora AI sidebar Zero-AI switch with global security defenses:
    /// - Turning it OFF while global Zero-AI is already OFF requires macOS Touch ID / password
    ///   and suspends relaxable security guards for authorized security testing (with mandatory Audit Log).
    /// - Turning it back ON from Dual Zero-AI bypass immediately restores ALL security defenses
    ///   (global Zero-AI, `Strict` Red-Tier NSPanel, Taint Tracking, default step budget, remote MCP confirmation).
    @discardableResult
    public func setOraAIZeroAIProtectionEnabled(
        _ enabled: Bool,
        reason: String = "驗證身分以關閉雙 Zero-AI 並進入安全測試模式（將暫時放寬高風險確認與跨源防線）"
    ) async -> Bool {
        let currentPolicy = coreService.getSecurityPolicy()
        let wasOraRespectingZeroAI = oraAIConfigStore.settings.respectZeroAIDomains

        if !enabled {
            if !currentPolicy.zeroAiDomainsEnabled {
                // Both Zero-AI switches will now be OFF -> require Touch ID and suspend relaxable guards.
                let bypassPolicy = SecurityPolicyConfig(
                    zeroAiDomainsEnabled: false,
                    userAllowlistDomains: currentPolicy.userAllowlistDomains,
                    redActionPolicy: .expertAutoApprove,
                    crossPaneTaintTrackingEnabled: false,
                    maxAgentSteps: SecurityPolicyConfig.maxExpertAgentSteps,
                    autoRevertMinutes: currentPolicy.autoRevertMinutes,
                    autoRevertOnWindowClose: currentPolicy.autoRevertOnWindowClose
                )
                isAuthenticating = true
                securityErrorMessage = nil
                securityStatusMessage = nil
                defer { isAuthenticating = false }

                do {
                    try await coreService.updateSecurityPolicyWithHumanAuth(
                        config: bypassPolicy,
                        authGate: authGate,
                        reason: reason
                    )
                    oraAIConfigStore.setRespectZeroAIDomains(false)
                    let applied = coreService.getSecurityPolicy()
                    activePolicy = applied
                    draftPolicy = applied
                    securityStatusMessage = "安全測試模式已啟用（雙 Zero-AI 已關閉，已暫時解除防線並啟用本機稽核日誌）。"
                    SecurityPolicyBroadcast.postDidChange(center: notificationCenter)
                    objectWillChange.send()
                    return true
                } catch {
                    let authoritative = coreService.getSecurityPolicy()
                    activePolicy = authoritative
                    draftPolicy = authoritative
                    securityErrorMessage = error.localizedDescription
                    SecurityPolicyBroadcast.postDidChange(center: notificationCenter)
                    objectWillChange.send()
                    return false
                }
            } else {
                // Global Zero-AI is still ON: only toggle Ora AI preference without relaxing core guards.
                oraAIConfigStore.setRespectZeroAIDomains(false)
                objectWillChange.send()
                return true
            }
        } else {
            // Re-enabling Ora AI Zero-AI switch: if we were in Dual Zero-AI bypass (both OFF),
            // automatically restore ALL security defenses back to Safe-by-Default immediately!
            let wasBothZeroAiOff = !currentPolicy.zeroAiDomainsEnabled && !wasOraRespectingZeroAI
            oraAIConfigStore.setRespectZeroAIDomains(true)
            if wasBothZeroAiOff {
                coreService.revertToSafeDefaultSecurityPolicy()
                let restored = coreService.getSecurityPolicy()
                activePolicy = restored
                draftPolicy = restored
                securityErrorMessage = nil
                securityStatusMessage = "已重新開啟 Zero-AI，所有安全防線已自動恢復。"
                SecurityPolicyBroadcast.postDidChange(center: notificationCenter)
            }
            objectWillChange.send()
            return true
        }
    }

    /// Restores Safe-by-Default protections immediately without lowering security,
    /// re-enabling both global and Ora AI Zero-AI switches together.
    public func restoreSafeDefaults() {
        coreService.revertToSafeDefaultSecurityPolicy()
        if !oraAIConfigStore.settings.respectZeroAIDomains {
            oraAIConfigStore.setRespectZeroAIDomains(true)
        }
        let restored = coreService.getSecurityPolicy()
        activePolicy = restored
        draftPolicy = restored
        securityErrorMessage = nil
        securityStatusMessage = "已還原預設安全設定，所有安全防線已重新啟用。"
        SecurityPolicyBroadcast.postDidChange(center: notificationCenter)
        objectWillChange.send()
    }

    // MARK: - Section 7: Extensions (.extensions)

    public func openChromeWebStore() {
        if let onOpenChromeWebStore {
            onOpenChromeWebStore()
            return
        }
        if let url = URL(string: Self.chromeWebStoreURL) {
            _ = NSWorkspace.shared.open(url)
        }
    }

    public func setDeveloperModeEnabled(_ enabled: Bool) {
        developerModeEnabled = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.developerModeEnabled)
        extensionsErrorMessage = nil
    }

    public func setBuiltInPdfViewerEnabled(_ enabled: Bool) {
        builtInPdfViewerEnabled = enabled
        pdfViewingMode = enabled ? .openInBrowser : .download
        browserPrefs.savePdfViewingMode(pdfViewingMode)
        postContentPreferencesBroadcast()
        extensionsErrorMessage = nil
    }

    public func setMediaRouterEnabled(_ enabled: Bool) {
        mediaRouterEnabled = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.mediaRouterEnabled)
        extensionsErrorMessage = nil
    }

    /// Reads and validates `<directoryURL>/manifest.json` using `LocalExtensionRecord.load(from:)`,
    /// persists the loaded extension list, and returns clear localized errors for invalid folders.
    @discardableResult
    public func loadUnpackedExtension(from directoryURL: URL) -> LocalExtensionRecord? {
        do {
            let record = try LocalExtensionRecord.load(from: directoryURL)
            if let existingIndex = loadedExtensions.firstIndex(where: {
                $0.id == record.id || $0.directoryPath == record.directoryPath
            }) {
                var updated = record
                updated.isEnabled = loadedExtensions[existingIndex].isEnabled
                loadedExtensions[existingIndex] = updated
            } else {
                loadedExtensions.append(record)
            }
            browserPrefs.saveCodable(loadedExtensions, forKey: BrowserPreferencesStore.Keys.loadedExtensions)
            extensionsErrorMessage = nil
            extensionsStatusMessage = "已載入「\(record.name)」v\(record.version)。"
            return record
        } catch {
            extensionsStatusMessage = nil
            extensionsErrorMessage = error.localizedDescription
            return nil
        }
    }

    public func toggleExtensionEnabled(id: String) {
        guard let index = loadedExtensions.firstIndex(where: { $0.id == id }) else { return }
        loadedExtensions[index].isEnabled.toggle()
        browserPrefs.saveCodable(loadedExtensions, forKey: BrowserPreferencesStore.Keys.loadedExtensions)
        extensionsErrorMessage = nil
    }

    public func removeExtension(id: String) {
        guard let index = loadedExtensions.firstIndex(where: { $0.id == id }) else { return }
        loadedExtensions.remove(at: index)
        browserPrefs.saveCodable(loadedExtensions, forKey: BrowserPreferencesStore.Keys.loadedExtensions)
        extensionsErrorMessage = nil
    }

    /// Synchronizes installed Chrome extensions directly from `chromeExtensionManager`,
    /// delegating restart checks to `chromeExtensionManager.requiresRestartToActivate(_:)`
    /// so UI state matches CEF runtime `prism_cef_is_extension_loaded_in_runtime` 100%.
    public func refreshInstalledChromeExtensions() {
        let latest = chromeExtensionManager.extensions
        installedChromeExtensions = latest
        pendingRestartExtensionIDs = Set(
            latest
                .filter { chromeExtensionManager.requiresRestartToActivate($0) }
                .map(\.id)
        )
    }

    /// Returns whether the extension requires a Prism relaunch to initialize full CEF runtime services.
    public func requiresRestartToActivate(_ record: ChromeExtensionRecord) -> Bool {
        chromeExtensionManager.requiresRestartToActivate(record)
    }

    /// Installs a Chrome extension from a Web Store URL or 32-character extension ID via `chromeExtensionManager`.
    @discardableResult
    public func installChromeExtensionFromInput() async -> Bool {
        let trimmed = chromeExtensionInstallInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isInstallingChromeExtension else { return false }

        isInstallingChromeExtension = true
        extensionsErrorMessage = nil
        defer { isInstallingChromeExtension = false }

        do {
            _ = try await chromeExtensionManager.installFromWebStore(input: trimmed)
            chromeExtensionInstallInput = ""
            refreshInstalledChromeExtensions()
            return true
        } catch {
            extensionsErrorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return false
        }
    }

    /// Loads an unpacked extension folder through `chromeExtensionManager` so it appears immediately
    /// in both Settings and the toolbar extension manager.
    @discardableResult
    public func loadUnpackedChromeExtension(from directoryURL: URL) -> ChromeExtensionRecord? {
        extensionsErrorMessage = nil
        do {
            let record = try chromeExtensionManager.loadUnpacked(from: directoryURL)
            refreshInstalledChromeExtensions()
            return record
        } catch {
            extensionsErrorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return nil
        }
    }

    /// Enables or disables a managed Chrome extension and syncs immediately with `CefBridge`.
    public func setChromeExtensionEnabled(_ enabled: Bool, id: String) {
        extensionsErrorMessage = nil
        chromeExtensionManager.setEnabled(enabled, forID: id)
        refreshInstalledChromeExtensions()
    }

    /// Pins or unpins a managed Chrome extension on the browser toolbar.
    public func setChromeExtensionPinnedToToolbar(_ pinned: Bool, id: String) {
        extensionsErrorMessage = nil
        chromeExtensionManager.setPinnedToToolbar(pinned, forID: id)
        refreshInstalledChromeExtensions()
    }

    /// Reloads a managed Chrome extension's `manifest.json` and content scripts.
    public func reloadChromeExtension(id: String) {
        extensionsErrorMessage = nil
        do {
            _ = try chromeExtensionManager.reloadExtension(id: id)
            refreshInstalledChromeExtensions()
        } catch {
            extensionsErrorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// Removes a managed Chrome extension from `chromeExtensionManager`.
    public func removeChromeExtension(id: String) {
        extensionsErrorMessage = nil
        chromeExtensionManager.removeExtension(id: id)
        refreshInstalledChromeExtensions()
    }

    /// Opens an extension's options page or Web Store detail URL through the integrated window handler.
    public func openChromeExtensionURL(_ rawURL: String) {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let onOpenExtensionURL {
            onOpenExtensionURL(trimmed)
            return
        }
        if let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(),
           (scheme == "http" || scheme == "https")
        {
            _ = NSWorkspace.shared.open(url)
        }
    }

    /// Broadcasts `.prismRequestAppRelaunch` so `PrismAppDelegate` cleanly restarts Prism
    /// while preserving all currently open tabs.
    public func requestAppRelaunchForExtensions() {
        NotificationCenter.default.post(name: .prismRequestAppRelaunch, object: nil)
        if notificationCenter !== NotificationCenter.default {
            notificationCenter.post(name: .prismRequestAppRelaunch, object: nil)
        }
    }

    private func installChromeExtensionsObserver() {
        let defaultToken = NotificationCenter.default.addObserver(
            forName: .prismExtensionsDidChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.refreshInstalledChromeExtensions()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.refreshInstalledChromeExtensions()
                }
            }
        }
        customToolsObserverBox.add(defaultToken)

        if notificationCenter !== NotificationCenter.default {
            let localToken = notificationCenter.addObserver(
                forName: .prismExtensionsDidChange,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.refreshInstalledChromeExtensions()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.refreshInstalledChromeExtensions()
                    }
                }
            }
            preferencesObserverBox.add(localToken)
        }
    }

    // MARK: - Section 8: Autofill & Passwords (.autofill) — Brave-Style Subpages & Keychain-Only Secrets

    /// Resolves an internal settings URL (`prism://settings/payments`, `contactInfo`, `passwords`,
    /// or `autofill`) into its matching `AutofillSubpage`.
    public nonisolated static func autofillSubpage(fromSettingsURL urlString: String) -> AutofillSubpage? {
        guard let slug = AddressBarInputResolver.settingsSectionSlug(for: urlString)?.lowercased() else {
            return nil
        }
        switch slug {
        case "autofill":
            return .overview
        case "passwords":
            return .passwords
        case "payments":
            return .payments
        case "contactinfo", "contact-info", "addresses":
            return .contactInfo
        default:
            return nil
        }
    }

    public func setDefaultAutofillProviderMode(_ mode: AutofillDefaultProviderMode) {
        defaultAutofillProviderMode = mode
        browserPrefs.saveDefaultAutofillProviderMode(mode)
        autofillErrorMessage = nil
        if mode == .extensionPreferred, let name = controllingAutofillExtensionName {
            autofillStatusMessage = "已將「\(name)」設為預設自動填入和密碼管理工具。"
        } else if mode == .browserBuiltIn {
            autofillStatusMessage = "已切換回 Prism 內建自動填入與密碼管理。"
        }
        postAutofillPreferencesBroadcast()
    }

    /// Invoked by the Brave-style "停用" button inside the "這項設定目前受「Bitwarden 密碼管理工具」控制" banner.
    /// Releases extension control over browser autofill settings and restores native controls immediately
    /// without uninstalling the extension.
    public func disableExtensionAutofillControl() {
        setDefaultAutofillProviderMode(.browserBuiltIn)
    }

    /// Re-enables Bitwarden (or installed password manager extension) as the default browser autofill manager.
    /// If Bitwarden is installed but currently disabled, re-enables it automatically first.
    public func enableExtensionAutofillControl() {
        if activeDefaultAutofillExtension == nil, let bw = installedBitwardenExtension, !bw.isEnabled {
            setChromeExtensionEnabled(true, id: bw.id)
        }
        setDefaultAutofillProviderMode(.extensionPreferred)
    }

    /// Invoked by the Brave-style "管理 ↗" button inside the extension-controlled banner:
    /// jumps straight to Settings -> Extensions with the controlling extension expanded.
    public func openControllingExtensionManagement() {
        let targetID = activeDefaultAutofillExtension?.id ?? installedBitwardenExtension?.id
        focusedExtensionID = targetID
        selectedTab = .extensions
        clearSearch()
    }

    /// Opens the official Chrome Web Store listing for Bitwarden so users without it can install in one click.
    public func openBitwardenStoreInstall() {
        openChromeExtensionURL(LanguageDownloadAutofillApplier.bitwardenWebStoreURL)
    }

    public func setOfferToSavePasswords(_ enabled: Bool) {
        offerToSavePasswords = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.offerToSavePasswords)
        autofillErrorMessage = nil
        postAutofillPreferencesBroadcast()
    }

    public func setAutoSignInEnabled(_ enabled: Bool) {
        autoSignInEnabled = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.autoSignInEnabled)
        autofillErrorMessage = nil
        postAutofillPreferencesBroadcast()
    }

    public func setAutofillAddressesEnabled(_ enabled: Bool) {
        autofillAddressesEnabled = enabled
        browserPrefs.saveBool(enabled, forKey: LanguageDownloadAutofillApplier.autofillAddressesEnabledDefaultsKey)
        autofillErrorMessage = nil
        postAutofillPreferencesBroadcast()
    }

    public func setPaymentAutofillEnabled(_ enabled: Bool) {
        paymentAutofillEnabled = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.paymentAutofillEnabled)
        autofillErrorMessage = nil
        postAutofillPreferencesBroadcast()
    }

    public func setRequireAuthBeforePaymentAutofill(_ enabled: Bool) {
        requireAuthBeforePaymentAutofill = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.requireAuthBeforePaymentAutofill)
        autofillErrorMessage = nil
        postAutofillPreferencesBroadcast()
    }

    public func setSavePaymentSecurityCodes(_ enabled: Bool) {
        savePaymentSecurityCodes = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.savePaymentSecurityCodes)
        autofillErrorMessage = nil
        postAutofillPreferencesBroadcast()
    }

    public func setAllowSitesToCheckPaymentMethods(_ enabled: Bool) {
        allowSitesToCheckPaymentMethods = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.allowSitesToCheckPaymentMethods)
        autofillErrorMessage = nil
        postAutofillPreferencesBroadcast()
    }

    public func setAllowAutofillInIncognito(_ enabled: Bool) {
        allowAutofillInIncognito = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.allowAutofillInIncognito)
        autofillErrorMessage = nil
        postAutofillPreferencesBroadcast()
    }

    private func postAutofillPreferencesBroadcast() {
        BrowserPreferencesBroadcast.postAutofillPreferencesChanged(
            offerToSavePasswords: offerToSavePasswords,
            autoSignInEnabled: autoSignInEnabled,
            autofillAddressesEnabled: autofillAddressesEnabled,
            paymentAutofillEnabled: paymentAutofillEnabled,
            defaultAutofillProviderMode: defaultAutofillProviderMode,
            requireAuthBeforePaymentAutofill: requireAuthBeforePaymentAutofill,
            savePaymentSecurityCodes: savePaymentSecurityCodes,
            allowSitesToCheckPaymentMethods: allowSitesToCheckPaymentMethods,
            allowAutofillInIncognito: allowAutofillInIncognito,
            center: notificationCenter
        )
    }

    /// Saves a payment card strictly inside macOS Keychain (`PrismKeychainStore`), persisting ONLY
    /// non-secret `SavedPaymentMethodMetadata` (brand, last 4 digits, cardholder name, expiry,
    /// nickname, Keychain account reference) to `UserDefaults`. Never writes full PAN or CVC in plaintext.
    @discardableResult
    public func savePaymentMethod(
        cardholderName rawHolder: String,
        cardNumber rawNumber: String,
        expiryMonth: Int,
        expiryYear: Int,
        nickname rawNickname: String = "",
        securityCode rawCvc: String = ""
    ) -> SavedPaymentMethodMetadata? {
        let digits = rawNumber.filter(\.isNumber)
        guard digits.count >= 12 && digits.count <= 19 else {
            autofillErrorMessage = "請輸入有效的信用卡／金融卡卡號（12 至 19 位數字）。"
            autofillStatusMessage = nil
            return nil
        }
        guard (1...12).contains(expiryMonth) else {
            autofillErrorMessage = "有效月份必須介於 01 至 12 之間。"
            autofillStatusMessage = nil
            return nil
        }
        let normalizedYear = expiryYear < 100 ? (2000 + expiryYear) : expiryYear
        guard (2024...2099).contains(normalizedYear) else {
            autofillErrorMessage = "請輸入有效的到期年份（例如 2029）。"
            autofillStatusMessage = nil
            return nil
        }

        let trimmedHolder = rawHolder.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNickname = rawNickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cvcDigits = rawCvc.filter(\.isNumber)
        if !cvcDigits.isEmpty && !(3...4).contains(cvcDigits.count) {
            autofillErrorMessage = "安全碼（CVC）必須為 3 或 4 位數字。"
            autofillStatusMessage = nil
            return nil
        }

        let recordID = UUID().uuidString.lowercased()
        let cardKey = SavedPaymentMethodMetadata.keychainIdentifier(forID: recordID)
        let cvcKey = SavedPaymentMethodMetadata.cvcKeychainIdentifier(forID: recordID)
        let shouldStoreCvc = savePaymentSecurityCodes && !cvcDigits.isEmpty

        do {
            try keychainStore.setSecret(digits, for: cardKey)
            if shouldStoreCvc {
                try keychainStore.setSecret(cvcDigits, for: cvcKey)
            }
            let metadata = SavedPaymentMethodMetadata(
                id: recordID,
                cardholderName: trimmedHolder.isEmpty ? "持卡人" : trimmedHolder,
                brand: SavedPaymentMethodMetadata.inferCardBrand(fromDigits: digits),
                last4: String(digits.suffix(4)),
                expiryMonth: expiryMonth,
                expiryYear: normalizedYear,
                nickname: trimmedNickname,
                hasCvcStored: shouldStoreCvc,
                keychainAccountName: cardKey.accountName,
                updatedAt: Date()
            )
            savedPaymentMethodMetadata.insert(metadata, at: 0)
            browserPrefs.saveCodable(
                savedPaymentMethodMetadata,
                forKey: BrowserPreferencesStore.Keys.savedPaymentMethodMetadata
            )
            autofillErrorMessage = nil
            autofillStatusMessage = "已將末四碼 \(metadata.last4) 的付款方式加密儲存至 macOS 鑰匙圈。"
            return metadata
        } catch {
            autofillErrorMessage = "儲存付款方式失敗：\(error.localizedDescription)"
            autofillStatusMessage = nil
            return nil
        }
    }

    /// Requires macOS Touch ID / system password before revealing a Keychain-stored payment card number.
    @discardableResult
    public func revealPaymentMethodCardNumber(id: String) async -> String? {
        guard let record = savedPaymentMethodMetadata.first(where: { $0.id == id }) else {
            autofillErrorMessage = "找不到指定的付款方式。"
            return nil
        }

        isAuthenticating = true
        autofillErrorMessage = nil
        defer { isAuthenticating = false }

        do {
            try await authGate.requireHumanAuthentication(
                reason: "請驗證身分以檢視末四碼 \(record.last4) 的完整卡號"
            )
            guard let secret = try keychainStore.getSecret(for: record.keychainIdentifier) else {
                autofillErrorMessage = "鑰匙圈中找不到末四碼 \(record.last4) 的卡號。"
                return nil
            }
            let plaintext = secret.exposeUTF8String()
            revealedCardNumberByID[id] = plaintext
            return plaintext
        } catch {
            revealedCardNumberByID.removeValue(forKey: id)
            autofillErrorMessage = error.localizedDescription
            return nil
        }
    }

    public func hideRevealedPaymentCard(id: String) {
        revealedCardNumberByID.removeValue(forKey: id)
    }

    public func hideAllRevealedPaymentCards() {
        revealedCardNumberByID.removeAll()
    }

    /// Permanently deletes a saved payment method from BOTH macOS Keychain and metadata storage.
    @discardableResult
    public func deletePaymentMethod(id: String) -> Bool {
        guard let index = savedPaymentMethodMetadata.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let record = savedPaymentMethodMetadata[index]
        do {
            try keychainStore.deleteSecret(for: record.keychainIdentifier)
            if record.hasCvcStored {
                try? keychainStore.deleteSecret(for: record.cvcKeychainIdentifier)
            }
            revealedCardNumberByID.removeValue(forKey: id)
            savedPaymentMethodMetadata.remove(at: index)
            browserPrefs.saveCodable(
                savedPaymentMethodMetadata,
                forKey: BrowserPreferencesStore.Keys.savedPaymentMethodMetadata
            )
            autofillErrorMessage = nil
            return true
        } catch {
            autofillErrorMessage = "刪除付款方式失敗：\(error.localizedDescription)"
            return false
        }
    }

    /// Saves a website password strictly inside `PrismKeychainStore`, persisting ONLY non-secret
    /// `SavedPasswordMetadata` (origin, username, Keychain account reference, timestamp) to `UserDefaults`.
    @discardableResult
    public func saveWebsitePassword(
        origin rawOrigin: String,
        username rawUsername: String,
        password rawPassword: String
    ) -> SavedPasswordMetadata? {
        let trimmedOrigin = rawOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUsername = rawUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOrigin.isEmpty else {
            autofillErrorMessage = "請輸入網站網址（例如 https://github.com）。"
            autofillStatusMessage = nil
            return nil
        }
        guard !trimmedUsername.isEmpty else {
            autofillErrorMessage = "請輸入帳號或電子郵件。"
            autofillStatusMessage = nil
            return nil
        }
        guard !rawPassword.isEmpty else {
            autofillErrorMessage = "密碼不可為空。"
            autofillStatusMessage = nil
            return nil
        }

        let resolvedURL = AddressBarInputResolver.resolve(trimmedOrigin, searchEngine: defaultSearchEngine)
        let canonicalOrigin: String
        let extractedOrigin = AddressBarInputResolver.origin(for: resolvedURL)
        if extractedOrigin != AddressBarInputResolver.blankURL {
            canonicalOrigin = extractedOrigin
        } else {
            canonicalOrigin = trimmedOrigin.lowercased()
        }

        let existingIndex = savedPasswordMetadata.firstIndex {
            $0.origin.caseInsensitiveCompare(canonicalOrigin) == .orderedSame
                && $0.username == trimmedUsername
        }
        let recordID = existingIndex.map { savedPasswordMetadata[$0].id } ?? UUID().uuidString.lowercased()
        let keyIdentifier = SavedPasswordMetadata.keychainIdentifier(forID: recordID)

        do {
            try keychainStore.setSecret(rawPassword, for: keyIdentifier)
            let metadata = SavedPasswordMetadata(
                id: recordID,
                origin: canonicalOrigin,
                username: trimmedUsername,
                keychainAccountName: keyIdentifier.accountName,
                updatedAt: Date()
            )
            if let existingIndex {
                savedPasswordMetadata[existingIndex] = metadata
            } else {
                savedPasswordMetadata.insert(metadata, at: 0)
            }
            browserPrefs.saveCodable(savedPasswordMetadata, forKey: BrowserPreferencesStore.Keys.savedPasswordMetadata)
            revealedPasswordByID.removeValue(forKey: recordID)
            autofillErrorMessage = nil
            autofillStatusMessage = "已儲存 \(canonicalOrigin) 的密碼。"
            return metadata
        } catch {
            autofillErrorMessage = "儲存密碼失敗：\(error.localizedDescription)"
            autofillStatusMessage = nil
            return nil
        }
    }

    /// Requires macOS Touch ID / system password via `LocalAuthGate` before reading a saved password
    /// from `PrismKeychainStore` into transient UI memory (`revealedPasswordByID`).
    @discardableResult
    public func revealWebsitePassword(id: String) async -> String? {
        guard let record = savedPasswordMetadata.first(where: { $0.id == id }) else {
            autofillErrorMessage = "找不到指定的密碼項目。"
            autofillStatusMessage = nil
            return nil
        }

        isAuthenticating = true
        autofillErrorMessage = nil
        autofillStatusMessage = nil
        defer { isAuthenticating = false }

        do {
            try await authGate.requireHumanAuthentication(
                reason: "請驗證身分以檢視 \(record.origin) 的已儲存密碼"
            )
            guard let secret = try keychainStore.getSecret(for: record.keychainIdentifier) else {
                autofillErrorMessage = "Keychain 中找不到 \(record.origin) 的密碼。"
                return nil
            }
            let plaintext = secret.exposeUTF8String()
            revealedPasswordByID[id] = plaintext
            return plaintext
        } catch {
            revealedPasswordByID.removeValue(forKey: id)
            autofillErrorMessage = error.localizedDescription
            return nil
        }
    }

    /// Copies a saved password to the pasteboard, enforcing Touch ID / system password authentication
    /// if the password is not already revealed in the current session.
    @discardableResult
    public func copyWebsitePassword(
        id: String,
        pasteboard: NSPasteboard = .general
    ) async -> Bool {
        let secretToCopy: String?
        if let revealed = revealedPasswordByID[id] {
            secretToCopy = revealed
        } else {
            secretToCopy = await revealWebsitePassword(id: id)
        }
        guard let secretToCopy else {
            return false
        }
        pasteboard.clearContents()
        let copied = pasteboard.setString(secretToCopy, forType: .string)
        if !copied {
            autofillErrorMessage = "無法寫入剪貼簿。"
        }
        return copied
    }

    public func hideRevealedPassword(id: String) {
        revealedPasswordByID.removeValue(forKey: id)
    }

    public func hideAllRevealedPasswords() {
        revealedPasswordByID.removeAll()
    }

    /// Permanently deletes a saved website password from BOTH `PrismKeychainStore` and metadata storage.
    @discardableResult
    public func deleteWebsitePassword(id: String) -> Bool {
        guard let index = savedPasswordMetadata.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let record = savedPasswordMetadata[index]
        do {
            try keychainStore.deleteSecret(for: record.keychainIdentifier)
            revealedPasswordByID.removeValue(forKey: id)
            savedPasswordMetadata.remove(at: index)
            browserPrefs.saveCodable(savedPasswordMetadata, forKey: BrowserPreferencesStore.Keys.savedPasswordMetadata)
            autofillErrorMessage = nil
            return true
        } catch {
            autofillErrorMessage = "刪除密碼失敗：\(error.localizedDescription)"
            autofillStatusMessage = nil
            return false
        }
    }

    @discardableResult
    public func saveAddress(
        fullName: String,
        street: String,
        city: String,
        postalCode: String,
        phone: String,
        email: String
    ) -> SavedAddressRecord? {
        let trimmedName = fullName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedStreet = street.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCity = city.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty || !trimmedStreet.isEmpty else {
            autofillErrorMessage = "請至少輸入姓名或街道地址。"
            autofillStatusMessage = nil
            return nil
        }

        let record = SavedAddressRecord(
            fullName: trimmedName,
            street: trimmedStreet,
            city: trimmedCity,
            postalCode: postalCode.trimmingCharacters(in: .whitespacesAndNewlines),
            phone: phone.trimmingCharacters(in: .whitespacesAndNewlines),
            email: email.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        savedAddresses.insert(record, at: 0)
        browserPrefs.saveCodable(savedAddresses, forKey: BrowserPreferencesStore.Keys.savedAddresses)
        autofillErrorMessage = nil
        return record
    }

    public func removeAddress(id: String) {
        savedAddresses.removeAll { $0.id == id }
        browserPrefs.saveCodable(savedAddresses, forKey: BrowserPreferencesStore.Keys.savedAddresses)
        autofillErrorMessage = nil
    }

    // MARK: - Section 9: Languages (.languages)

    /// Updates the browser interface display language, promotes its BCP-47 code to index 0
    /// of `preferredLanguages`, persists both, and broadcasts `didChangeLanguagesNotification`
    /// so menus and UI refresh immediately.
    public func setInterfaceDisplayLanguage(_ language: InterfaceDisplayLanguage) {
        interfaceDisplayLanguage = language
        browserPrefs.saveInterfaceDisplayLanguage(language)

        var updated = preferredLanguages.filter {
            $0.caseInsensitiveCompare(language.rawValue) != .orderedSame
        }
        updated.insert(language.rawValue, at: 0)
        preferredLanguages = updated
        persistAndBroadcastLanguages("介面顯示語言已切換為「\(language.displayName)」。")
    }

    public func addPreferredLanguage(_ code: String) {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !preferredLanguages.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            return
        }
        preferredLanguages.append(trimmed)
        persistAndBroadcastLanguages("已新增語言：\(BrowserLanguageOption.displayName(for: trimmed))。")
    }

    public func movePreferredLanguageToTop(_ code: String) {
        guard let index = preferredLanguages.firstIndex(where: { $0.caseInsensitiveCompare(code) == .orderedSame }),
              index > 0
        else { return }
        let selected = preferredLanguages.remove(at: index)
        preferredLanguages.insert(selected, at: 0)
        let mappedInterface = InterfaceDisplayLanguage.from(languageCode: selected)
        interfaceDisplayLanguage = mappedInterface
        browserPrefs.saveInterfaceDisplayLanguage(mappedInterface)
        persistAndBroadcastLanguages("已將「\(BrowserLanguageOption.displayName(for: selected))」移至最優先。")
    }

    public func removePreferredLanguage(_ code: String) {
        guard preferredLanguages.count > 1 else {
            return
        }
        preferredLanguages.removeAll { $0.caseInsensitiveCompare(code) == .orderedSame }
        if let first = preferredLanguages.first {
            let mapped = InterfaceDisplayLanguage.from(languageCode: first)
            interfaceDisplayLanguage = mapped
            browserPrefs.saveInterfaceDisplayLanguage(mapped)
        }
        persistAndBroadcastLanguages("已移除語言：\(BrowserLanguageOption.displayName(for: code))。")
    }

    public func setSpellCheckEnabled(_ enabled: Bool) {
        spellCheckEnabled = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.spellCheckEnabled)
        BrowserPreferencesBroadcast.postLanguagesChanged(
            preferredLanguages: preferredLanguages,
            spellCheckEnabled: spellCheckEnabled,
            interfaceDisplayLanguage: interfaceDisplayLanguage,
            offerPageTranslation: offerPageTranslation,
            center: notificationCenter
        )
    }

    public func setOfferPageTranslation(_ enabled: Bool) {
        offerPageTranslation = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.offerPageTranslation)
        BrowserPreferencesBroadcast.postLanguagesChanged(
            preferredLanguages: preferredLanguages,
            spellCheckEnabled: spellCheckEnabled,
            interfaceDisplayLanguage: interfaceDisplayLanguage,
            offerPageTranslation: offerPageTranslation,
            center: notificationCenter
        )
    }

    private func persistAndBroadcastLanguages(_ message: String) {
        browserPrefs.saveStringArray(preferredLanguages, forKey: BrowserPreferencesStore.Keys.preferredLanguages)
        BrowserPreferencesBroadcast.postLanguagesChanged(
            preferredLanguages: preferredLanguages,
            spellCheckEnabled: spellCheckEnabled,
            interfaceDisplayLanguage: interfaceDisplayLanguage,
            offerPageTranslation: offerPageTranslation,
            center: notificationCenter
        )
        languagesStatusMessage = message
    }

    // MARK: - Section 10: Downloads (.downloads)

    @discardableResult
    public func setDownloadDirectoryPath(_ rawPath: String) -> Bool {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            downloadsErrorMessage = "下載資料夾路徑不可為空。"
            downloadsStatusMessage = nil
            return false
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        downloadDirectoryPath = expanded
        browserPrefs.saveString(expanded, forKey: BrowserPreferencesStore.Keys.downloadDirectoryPath)
        BrowserPreferencesBroadcast.postDownloadPreferencesChanged(
            directoryPath: expanded,
            askWhereToSaveBeforeDownload: askWhereToSaveBeforeDownload,
            center: notificationCenter
        )
        downloadsErrorMessage = nil
        downloadsStatusMessage = "下載位置已更新為：\(expanded)"
        return true
    }

    public func setAskWhereToSaveBeforeDownload(_ enabled: Bool) {
        askWhereToSaveBeforeDownload = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.askWhereToSaveBeforeDownload)
        BrowserPreferencesBroadcast.postDownloadPreferencesChanged(
            directoryPath: downloadDirectoryPath,
            askWhereToSaveBeforeDownload: enabled,
            center: notificationCenter
        )
        downloadsErrorMessage = nil
    }

    public func openDownloadsPage() {
        if let onOpenDownloadsPage {
            onOpenDownloadsPage()
            downloadsErrorMessage = nil
        }
    }

    // MARK: - Section 11: Accessibility (.accessibility)

    public func setHighContrastEnabled(_ enabled: Bool) {
        highContrastEnabled = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.highContrastEnabled)
        postAccessibilityBroadcast()
    }

    public func setHighlightKeyboardFocus(_ enabled: Bool) {
        highlightKeyboardFocus = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.highlightKeyboardFocus)
        postAccessibilityBroadcast()
    }

    public func setRespectReduceMotion(_ enabled: Bool) {
        respectReduceMotion = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.respectReduceMotion)
        postAccessibilityBroadcast()
    }

    public func setCaretBrowsingEnabled(_ enabled: Bool) {
        caretBrowsingEnabled = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.caretBrowsingEnabled)
        postAccessibilityBroadcast()
    }

    public func setLiveCaptionsEnabled(_ enabled: Bool) {
        liveCaptionsEnabled = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.liveCaptionsEnabled)
        postAccessibilityBroadcast()
    }

    public func setCaptionTextSize(_ size: CaptionTextSize) {
        captionTextSize = size
        browserPrefs.saveCaptionTextSize(size)
        postAccessibilityBroadcast()
    }

    public func setMinimumFontSizePt(_ sizePt: Int) {
        let resolved = BrowserPreferencesStore.supportedMinimumFontSizesPt.contains(sizePt)
            ? sizePt
            : BrowserPreferencesStore.defaultMinimumFontSizePt
        minimumFontSizePt = resolved
        browserPrefs.saveInt(resolved, forKey: BrowserPreferencesStore.Keys.minimumFontSizePt)
        syncSharedTypographyScaleIfDefaultChannel(minimumFontSizePt: resolved)
        postAccessibilityBroadcast()
    }

    private func postAccessibilityBroadcast() {
        notificationCenter.post(
            name: BrowserPreferencesBroadcast.didChangeAccessibilityPreferencesNotification,
            object: nil,
            userInfo: [
                BrowserPreferencesBroadcast.highContrastEnabledUserInfoKey: highContrastEnabled,
                BrowserPreferencesBroadcast.highlightKeyboardFocusUserInfoKey: highlightKeyboardFocus,
                BrowserPreferencesBroadcast.respectReduceMotionUserInfoKey: respectReduceMotion,
                AccessibilitySystemNotificationKeys.reduceMotionEnabledUserInfoKey: respectReduceMotion,
                BrowserPreferencesBroadcast.caretBrowsingEnabledUserInfoKey: caretBrowsingEnabled,
                BrowserPreferencesBroadcast.liveCaptionsEnabledUserInfoKey: liveCaptionsEnabled,
                BrowserPreferencesBroadcast.captionTextSizeUserInfoKey: captionTextSize.rawValue,
                BrowserPreferencesBroadcast.minimumFontSizePtUserInfoKey: minimumFontSizePt,
            ]
        )
    }

    // MARK: - Section 12: System (.system) Hibernation, Hardware Acceleration, Proxy & Reset

    /// Enables or disables automatic idle / memory-pressure stateful tab hibernation.
    public func setTabHibernationEnabled(_ enabled: Bool) {
        isTabHibernationEnabled = enabled
        preferencesStore?.set(enabled, forKey: Self.hibernationEnabledDefaultsKey)
        postHibernationConfigurationChanged()
        postSystemPreferencesBroadcast()
    }

    /// Updates the idle hibernation timeout in minutes (default 15 min, clamped to 1...120 min).
    public func setTabHibernationIdleMinutes(_ minutes: Int) {
        let clamped = Self.clampIdleMinutes(minutes)
        tabHibernationIdleMinutes = clamped
        preferencesStore?.set(clamped, forKey: Self.hibernationIdleMinutesDefaultsKey)
        postHibernationConfigurationChanged()
        postSystemPreferencesBroadcast()
    }

    public func setMemorySaverMode(_ enabled: Bool) {
        memorySaverMode = enabled
        browserPrefs.saveBool(enabled, forKey: AccessibilitySystemNotificationKeys.memorySaverModeDefaultsKey)
        postSystemPreferencesBroadcast()
    }

    public func setEnergySaverMode(_ enabled: Bool) {
        energySaverMode = enabled
        browserPrefs.saveBool(enabled, forKey: AccessibilitySystemNotificationKeys.energySaverModeDefaultsKey)
        postSystemPreferencesBroadcast()
    }

    public func setHardwareAccelerationEnabled(_ enabled: Bool) {
        hardwareAccelerationEnabled = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.hardwareAccelerationEnabled)
        postSystemPreferencesBroadcast()
    }

    public func setContinueRunningInBackground(_ enabled: Bool) {
        continueRunningInBackground = enabled
        browserPrefs.saveBool(enabled, forKey: BrowserPreferencesStore.Keys.continueRunningInBackground)
        postSystemPreferencesBroadcast()
    }

    private func postSystemPreferencesBroadcast() {
        notificationCenter.post(
            name: BrowserPreferencesBroadcast.didChangeSystemPreferencesNotification,
            object: nil,
            userInfo: [
                BrowserPreferencesBroadcast.hardwareAccelerationEnabledUserInfoKey: hardwareAccelerationEnabled,
                BrowserPreferencesBroadcast.continueRunningInBackgroundUserInfoKey: continueRunningInBackground,
                AccessibilitySystemNotificationKeys.memorySaverModeUserInfoKey: memorySaverMode,
                AccessibilitySystemNotificationKeys.energySaverModeUserInfoKey: energySaverMode,
                AccessibilitySystemNotificationKeys.isTabHibernationEnabledUserInfoKey: isTabHibernationEnabled,
                AccessibilitySystemNotificationKeys.tabHibernationIdleMinutesUserInfoKey: tabHibernationIdleMinutes,
            ]
        )
    }

    /// Opens macOS System Settings -> Network so users can configure system proxy servers.
    @discardableResult
    public func openSystemProxySettings() -> Bool {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") else {
            return false
        }
        return NSWorkspace.shared.open(url)
    }

    /// Resets Appearance, Content, Shields, Privacy, Search, Downloads, Languages, Accessibility, System,
    /// and Get Started startup preferences back to safe defaults.
    /// Strictly preserves macOS Keychain API keys, saved website passwords, and bookmarks.
    public func resetAllBrowserPreferencesToDefaults() {
        browserPrefs.resetResettablePreferences()
        preferencesStore?.removeObject(forKey: Self.bookmarksBarDisplayModeDefaultsKey)
        preferencesStore?.removeObject(forKey: Self.showTabSearchButtonDefaultsKey)
        preferencesStore?.removeObject(forKey: Self.showHomeButtonDefaultsKey)
        preferencesStore?.removeObject(forKey: Self.showOmniboxSuggestionsDefaultsKey)
        preferencesStore?.removeObject(forKey: Self.sidePanelEnabledDefaultsKey)
        preferencesStore?.removeObject(forKey: Self.sidePanelDefaultAiReadDefaultsKey)
        preferencesStore?.removeObject(forKey: Self.showShieldsBlockedCountDefaultsKey)
        preferencesStore?.removeObject(forKey: Self.defaultShieldLevelDefaultsKey)
        preferencesStore?.removeObject(forKey: Self.upgradeHttpsEnabledDefaultsKey)
        preferencesStore?.removeObject(forKey: Self.blockFingerprintingEnabledDefaultsKey)
        preferencesStore?.removeObject(forKey: Self.cookieBlockingLevelDefaultsKey)
        preferencesStore?.removeObject(forKey: Self.hibernationEnabledDefaultsKey)
        preferencesStore?.removeObject(forKey: Self.hibernationIdleMinutesDefaultsKey)
        preferencesStore?.removeObject(forKey: SearchEnginePreference.userDefaultsKey)
        preferencesStore?.removeObject(forKey: PrivacyAndClearDataApplier.Keys.globalPrivacyControl)
        preferencesStore?.removeObject(forKey: PrivacyAndClearDataApplier.Keys.blockThirdPartyCookies)
        preferencesStore?.removeObject(forKey: PrivacyAndClearDataApplier.Keys.clearBrowsingDataOnExit)
        preferencesStore?.removeObject(forKey: LanguageDownloadAutofillApplier.autofillAddressesEnabledDefaultsKey)
        preferencesStore?.removeObject(forKey: AccessibilitySystemNotificationKeys.memorySaverModeDefaultsKey)
        preferencesStore?.removeObject(forKey: AccessibilitySystemNotificationKeys.energySaverModeDefaultsKey)

        // Restore Get Started
        profileDisplayName = BrowserPreferencesStore.defaultProfileDisplayName
        profileAccentColorHex = BrowserPreferencesStore.defaultProfileAccentColorHex
        startupBehavior = .newTab
        startupSpecificURLs = []
        draftStartupURL = ""

        // Restore Appearance
        themeMode = .system
        themeMode.applyToApplication()
        defaultPageZoomPercent = BrowserPreferencesStore.defaultPageZoomPercent
        defaultFontSizePt = BrowserPreferencesStore.defaultFontSizePt
        fontSizePreset = .medium
        bookmarksBarDisplayMode = .newTabOnly
        showTabSearchButton = true
        showHomeButton = false
        showAiToolboxButton = true
        showWorkflowRecorderButton = true
        homeButtonDestination = .newTab
        homeButtonCustomURL = ""
        showOmniboxSuggestions = true
        isSidePanelEnabled = true
        sidePanelDisplayBehavior = .always
        sidePanelPosition = .right
        defaultSidePanelAiReadEnabled = true

        // Restore Content
        newTabUseAuroraBackground = true
        newTabShowStatsCard = true
        newTabShowQuickAccessCard = true
        defaultFontFamily = .system
        mediaAutoplayPolicy = .blockAudio
        pdfViewingMode = .openInBrowser
        builtInPdfViewerEnabled = true
        youtubeLive4xGuardEnabled = true
        autoReaderModeEnabled = false
        locationPermission = .ask
        cameraPermission = .ask
        microphonePermission = .ask
        notificationsPermission = .ask
        clipboardPermission = .ask

        // Restore Shields
        showShieldsBlockedCount = true
        defaultShieldLevel = .standard
        httpsUpgradeLevel = .standard
        upgradeHttpsEnabled = true
        fingerprintingBlockingLevel = .standard
        blockFingerprintingEnabled = true
        cookieBlockingLevel = "僅封鎖跨網站"
        blockScriptsByDefault = false
        blockSocialEmbeds = true

        // Restore Privacy
        sendDoNotTrackHeader = true
        globalPrivacyControlEnabled = true
        blockThirdPartyCookies = true
        clearBrowsingDataOnExit = false
        safeBrowsingLevel = .standard
        safeBrowsingProtectionEnabled = true
        dnsOverHttpsProvider = .osDefault

        // Restore Autofill toggles (strictly preserving Keychain passwords, payment cards & saved addresses)
        defaultAutofillProviderMode = .extensionPreferred
        offerToSavePasswords = true
        autoSignInEnabled = false
        autofillAddressesEnabled = true
        paymentAutofillEnabled = false
        requireAuthBeforePaymentAutofill = false
        savePaymentSecurityCodes = true
        allowSitesToCheckPaymentMethods = true
        allowAutofillInIncognito = false
        postAutofillPreferencesBroadcast()

        // Restore Search Engines
        defaultSearchEngine = .google
        privateWindowSearchEngine = .duckDuckGo
        selectedSearchEngine = .google
        selectedPrivateSearchEngine = .duckDuckGo

        // Restore Languages
        preferredLanguages = BrowserPreferencesStore.defaultPreferredLanguages
        interfaceDisplayLanguage = .zhTW
        spellCheckEnabled = true
        offerPageTranslation = true

        // Restore Downloads
        downloadDirectoryPath = BrowserPreferencesStore.defaultDownloadDirectoryPath
        askWhereToSaveBeforeDownload = false

        // Restore Accessibility
        highContrastEnabled = false
        highlightKeyboardFocus = true
        respectReduceMotion = true
        caretBrowsingEnabled = false
        liveCaptionsEnabled = false
        captionTextSize = .medium
        minimumFontSizePt = BrowserPreferencesStore.defaultMinimumFontSizePt

        // Restore System
        isTabHibernationEnabled = true
        tabHibernationIdleMinutes = Self.defaultHibernationIdleMinutes
        hardwareAccelerationEnabled = true
        continueRunningInBackground = false
        memorySaverMode = false
        energySaverMode = false

        syncSharedTypographyScaleIfDefaultChannel(
            fontSizePreset: fontSizePreset,
            defaultFontSizePt: defaultFontSizePt,
            minimumFontSizePt: 0,
            defaultFontFamily: defaultFontFamily,
            defaultPageZoomPercent: defaultPageZoomPercent
        )

        // Broadcast all restored settings to open windows
        BrowserPreferencesBroadcast.postStartupBehaviorChanged(
            behavior: startupBehavior,
            specificURLs: startupSpecificURLs,
            center: notificationCenter
        )
        BrowserPreferencesBroadcast.postThemeModeChanged(themeMode, center: notificationCenter)
        BrowserPreferencesBroadcast.postDefaultZoomChanged(
            zoomPercent: defaultPageZoomPercent,
            fontSizePt: defaultFontSizePt,
            fontSizePreset: fontSizePreset,
            center: notificationCenter
        )
        BraveAppearanceBroadcast.postBookmarksBarDisplayModeChanged(bookmarksBarDisplayMode, center: notificationCenter)
        BraveAppearanceBroadcast.postShowTabSearchButtonChanged(showTabSearchButton, center: notificationCenter)
        BraveAppearanceBroadcast.postShowHomeButtonChanged(showHomeButton, center: notificationCenter)
        BrowserPreferencesBroadcast.postToolbarButtonsVisibilityChanged(
            showAiToolboxButton: showAiToolboxButton,
            showWorkflowRecorderButton: showWorkflowRecorderButton,
            center: notificationCenter
        )
        BrowserPreferencesBroadcast.postHomeButtonDestinationChanged(
            destination: homeButtonDestination,
            customURL: homeButtonCustomURL,
            center: notificationCenter
        )
        BraveAppearanceBroadcast.postShowOmniboxSuggestionsChanged(showOmniboxSuggestions, center: notificationCenter)
        SidePanelPreferencesBroadcast.postFeatureEnabledChanged(isSidePanelEnabled, center: notificationCenter)
        SidePanelPreferencesBroadcast.postDefaultAiReadChanged(defaultSidePanelAiReadEnabled, center: notificationCenter)
        BrowserPreferencesBroadcast.postSidePanelPreferencesChanged(
            displayBehavior: sidePanelDisplayBehavior,
            position: sidePanelPosition,
            center: notificationCenter
        )
        postContentPreferencesBroadcast()
        postSitePermissionsBroadcast()
        BraveAppearanceBroadcast.postShowShieldsBlockedCountChanged(showShieldsBlockedCount, center: notificationCenter)
        BraveAppearanceBroadcast.postDefaultShieldLevelChanged(defaultShieldLevel, center: notificationCenter)
        postShieldsPreferencesBroadcast()
        postPrivacyPreferencesBroadcast()
        SearchEnginePreferenceBroadcast.postDidChange(defaultSearchEngine, center: notificationCenter)
        BrowserPreferencesBroadcast.postSearchEnginesChanged(
            defaultEngine: selectedSearchEngine,
            privateEngine: selectedPrivateSearchEngine,
            center: notificationCenter
        )
        BrowserPreferencesBroadcast.postLanguagesChanged(
            preferredLanguages: preferredLanguages,
            spellCheckEnabled: spellCheckEnabled,
            interfaceDisplayLanguage: interfaceDisplayLanguage,
            offerPageTranslation: offerPageTranslation,
            center: notificationCenter
        )
        BrowserPreferencesBroadcast.postDownloadPreferencesChanged(
            directoryPath: downloadDirectoryPath,
            askWhereToSaveBeforeDownload: askWhereToSaveBeforeDownload,
            center: notificationCenter
        )
        postAccessibilityBroadcast()
        postAutofillPreferencesBroadcast()
        postHibernationConfigurationChanged()
        postSystemPreferencesBroadcast()

        systemStatusMessage = "已將設定還原為原始預設值。"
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

    // MARK: - Section 13: AI Engine Keys (macOS Keychain ONLY)

    public func refreshKeychainStatuses() {
        let candidates = ProviderKeyDescriptor.allProviders.map(\.identifier) + [.cloudflareNamedTunnelToken]
        do {
            let present = try keychainStore.configuredIdentifiers(in: candidates)
            configuredKeys = present
            isCloudflareTunnelTokenConfigured = present.contains(.cloudflareNamedTunnelToken)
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
            keyErrorMessage = "請輸入有效的金鑰。"
            keyStatusMessage = nil
            return false
        }

        do {
            try keychainStore.setSecret(trimmed, for: identifier)
            // Immediately clear draft input so plaintext does not linger in UI memory.
            draftInputs[identifier] = ""
            configuredKeys.insert(identifier)
            keyErrorMessage = nil
            keyStatusMessage = "已儲存 \(identifier.displayName)。"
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
            keyStatusMessage = "已移除 \(identifier.displayName)。"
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
            keyErrorMessage = "請輸入有效的 http:// 或 https:// 網址，且不可包含帳號密碼。"
            keyStatusMessage = nil
            return false
        }
        ollamaEndpoint = sanitized
        preferencesStore?.set(sanitized, forKey: Self.ollamaDefaultsKey)
        keyErrorMessage = nil
        keyStatusMessage = "已更新 Ollama 端點。"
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

    // MARK: - Section 14: Local MCP Server & External Client Config Generator

    /// Starts the local loopback-only `prism-mcp-server` (`127.0.0.1:<port>`) with `--enable-extensions`
    /// and coordinates the live `AuthenticatedSessionBridgeServer`.
    @discardableResult
    public func startLocalMcpServer(
        port: UInt16? = nil,
        seedDemoTargets: Bool = false,
        enableExtensions: Bool = true,
        autoStartSessionBridge: Bool = true
    ) async -> Bool {
        let resolvedPort: UInt16
        if let port {
            resolvedPort = port
        } else {
            let trimmed = mcpPortInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                resolvedPort = 0
            } else if let parsed = UInt16(trimmed) {
                resolvedPort = parsed
            } else {
                mcpErrorMessage = "埠號必須為 0（自動）或 1–65535 之間的整數。"
                mcpStatusMessage = nil
                return false
            }
        }

        isMcpServerBusy = true
        mcpErrorMessage = nil
        mcpStatusMessage = nil
        defer { isMcpServerBusy = false }

        do {
            let customToolsPath = customMcpToolRegistry.sharedFileURL?.path
            let status = try await mcpServerController.startHttpServer(
                port: resolvedPort,
                dataDir: coreService.dataDirectoryPath,
                zeroAiConfigPath: coreService.zeroAiConfigPath,
                seedDemoTargets: seedDemoTargets,
                enableExtensions: enableExtensions,
                customToolsFilePath: customToolsPath,
                autoStartSessionBridge: autoStartSessionBridge
            )
            syncMcpServerStateFromController()
            refreshCustomMcpTools()
            mcpStatusMessage = "本機 MCP 伺服器運行中（\(status.boundAddress)）。"
            return true
        } catch {
            syncMcpServerStateFromController()
            mcpErrorMessage = error.localizedDescription
            return false
        }
    }

    /// Refreshes the list of published Zero-Code Web-to-MCP custom tools.
    public func refreshCustomMcpTools() {
        try? customMcpToolRegistry.reloadFromDisk()
        customMcpTools = customMcpToolRegistry.tools
    }

    /// Deletes a published custom Web-to-MCP tool by name.
    @discardableResult
    public func removeCustomMcpTool(named name: String) -> Bool {
        do {
            let removed = try customMcpToolRegistry.removeTool(named: name)
            customMcpTools = customMcpToolRegistry.tools
            mcpErrorMessage = nil
            return removed
        } catch {
            mcpErrorMessage = error.localizedDescription
            return false
        }
    }

    private func installCustomMcpToolsObserver() {
        let token = NotificationCenter.default.addObserver(
            forName: .prismCustomMcpToolsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshCustomMcpTools()
            }
        }
        customToolsObserverBox.add(token)
    }

    /// Stops the local `prism-mcp-server` child process and coordinated session bridge cleanly.
    public func stopLocalMcpServer() {
        if RemoteMcpTunnelController.shared.isRunning {
            RemoteMcpTunnelController.shared.stopAndRevoke()
        }
        mcpServerController.stop()
        syncRemoteMcpTunnelStateFromController()
        syncMcpServerStateFromController()
        mcpErrorMessage = nil
        mcpStatusMessage = "本機 MCP 伺服器已停止。"
    }

    /// Saves the fixed-domain hostname, fixed local port, and auto-start toggle to `UserDefaults`
    /// (never stores secrets). Normalizes URL inputs like `https://mcp.example.com/mcp` to `mcp.example.com`.
    @discardableResult
    public func saveRemoteMcpFixedDomainSettings() -> Bool {
        let normalizedHost = RemoteMcpTunnelController.normalizePublicHostname(remoteMcpFixedHostnameInput)
        if !normalizedHost.isEmpty {
            guard RemoteMcpTunnelController.isValidPublicHostname(normalizedHost) else {
                remoteMcpErrorMessage = RemoteMcpTunnelError.invalidPublicHostname(remoteMcpFixedHostnameInput).localizedDescription
                return false
            }
            remoteMcpFixedHostnameInput = normalizedHost
        }

        let trimmedPort = remoteMcpFixedPortInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedPort: UInt16
        if trimmedPort.isEmpty {
            parsedPort = RemoteMcpFixedDomainPreferences.defaultLocalPort
        } else if let p = UInt16(trimmedPort), p > 0 {
            parsedPort = p
        } else {
            remoteMcpErrorMessage = "固定本機埠號必須為 1–65535 之間的整數（建議 49200）。"
            return false
        }
        remoteMcpFixedPortInput = String(parsedPort)
        mcpPortInput = String(parsedPort)

        var prefs = RemoteMcpFixedDomainPreferences.load(from: preferencesStore)
        prefs.mode = remoteMcpFixedMode
        prefs.fixedHostname = normalizedHost
        prefs.fixedLocalPort = parsedPort
        prefs.autoStartOnLaunch = remoteMcpAutoStartOnLaunch
        prefs.save(to: preferencesStore)
        remoteMcpErrorMessage = nil
        return true
    }

    /// Switches between Project Prism's free official fixed-domain Relay and a custom Cloudflare domain.
    public func setRemoteMcpFixedMode(_ mode: RemoteMcpFixedDomainMode) {
        guard remoteMcpFixedMode != mode else { return }
        remoteMcpFixedMode = mode
        var prefs = RemoteMcpFixedDomainPreferences.load(from: preferencesStore)
        prefs.mode = mode
        prefs.save(to: preferencesStore)
        remoteMcpErrorMessage = nil
    }

    /// Saves the Cloudflare Named Tunnel Token strictly into macOS Keychain and clears UI draft memory.
    @discardableResult
    public func saveCloudflareNamedTunnelToken(_ rawToken: String? = nil) -> Bool {
        let candidate = (rawToken ?? remoteMcpTunnelTokenDraft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty,
              !candidate.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else {
            remoteMcpErrorMessage = "請輸入有效的 Cloudflare Tunnel Token。"
            return false
        }
        do {
            try keychainStore.setSecret(candidate, for: .cloudflareNamedTunnelToken)
            remoteMcpTunnelTokenDraft = ""
            configuredKeys.insert(.cloudflareNamedTunnelToken)
            isCloudflareTunnelTokenConfigured = true
            remoteMcpErrorMessage = nil
            mcpStatusMessage = "已將 Cloudflare Tunnel Token 安全儲存於 macOS 鑰匙圈。"
            return true
        } catch {
            remoteMcpErrorMessage = "無法儲存 Tunnel Token 至鑰匙圈：\(error.localizedDescription)"
            return false
        }
    }

    /// Removes the Cloudflare Named Tunnel Token from macOS Keychain.
    @discardableResult
    public func clearCloudflareNamedTunnelToken() -> Bool {
        do {
            try keychainStore.deleteSecret(for: .cloudflareNamedTunnelToken)
            remoteMcpTunnelTokenDraft = ""
            configuredKeys.remove(.cloudflareNamedTunnelToken)
            isCloudflareTunnelTokenConfigured = false
            remoteMcpErrorMessage = nil
            mcpStatusMessage = "已從鑰匙圈移除 Cloudflare Tunnel Token。"
            return true
        } catch {
            remoteMcpErrorMessage = error.localizedDescription
            return false
        }
    }

    /// Updates whether the fixed-domain Remote MCP tunnel auto-restores on Prism launch.
    public func setRemoteMcpAutoStartOnLaunch(_ enabled: Bool) {
        remoteMcpAutoStartOnLaunch = enabled
        var prefs = RemoteMcpFixedDomainPreferences.load(from: preferencesStore)
        prefs.autoStartOnLaunch = enabled
        prefs.save(to: preferencesStore)
    }

    /// Emergency Kill Switch: immediately cuts the active Remote MCP HTTPS tunnel, disables auto-reconnect,
    /// and revokes every OAuth 2.1 session token (including removing any persisted `0600` OAuth state file).
    public func triggerRemoteMcpKillSwitch() async {
        isRemoteMcpTunnelBusy = true
        remoteMcpErrorMessage = nil
        defer { isRemoteMcpTunnelBusy = false }

        RemoteMcpFixedDomainPreferences.setDesiredActive(false, in: preferencesStore)

        let serverController = mcpServerController
        await RemoteMcpTunnelController.shared.triggerKillSwitch {
            await serverController.revokeRemoteSessionsAndDisableRemoteMode()
            if serverController !== LocalMcpServerController.shared {
                await LocalMcpServerController.shared.revokeRemoteSessionsAndDisableRemoteMode()
            }
        }
        syncRemoteMcpTunnelStateFromController()
        syncMcpServerStateFromController()
        mcpStatusMessage = "已中斷遠端隧道並撤銷所有遠端 OAuth 連線。"
    }

    /// Starts or stops the persistent fixed-domain Remote MCP connection:
    /// - `.officialFreeRelay` (default): zero-config $0 Cloudflare Workers Relay via native WebSocket
    ///   (`https://prism-mcp-relay.gjellerup1857.workers.dev/d/<device_id>/mcp`), no CLI install or domain needed.
    /// - `.customCloudflareDomain`: user-owned Cloudflare Named Tunnel (`cloudflared tunnel run`).
    public func toggleRemoteMcpTunnel() async {
        let tunnel = RemoteMcpTunnelController.shared
        if tunnel.isRunning || isRemoteMcpTunnelRunning {
            await triggerRemoteMcpKillSwitch()
            return
        }

        isRemoteMcpTunnelBusy = true
        remoteMcpErrorMessage = nil
        defer { isRemoteMcpTunnelBusy = false }

        if remoteMcpFixedMode == .officialFreeRelay {
            do {
                let (identity, secret) = try PrismOfficialRelayIdentity.loadOrCreate(
                    userDefaults: preferencesStore,
                    keychainStore: keychainStore
                )
                officialRelayEndpointURL = identity.publicMcpEndpointURL
                let fixedPort = UInt16(remoteMcpFixedPortInput.trimmingCharacters(in: .whitespacesAndNewlines))
                    ?? RemoteMcpFixedDomainPreferences.defaultLocalPort
                let customToolsPath = customMcpToolRegistry.sharedFileURL?.path
                let serverStatus = try await mcpServerController.startHttpServer(
                    port: fixedPort,
                    dataDir: coreService.dataDirectoryPath,
                    zeroAiConfigPath: coreService.zeroAiConfigPath,
                    seedDemoTargets: false,
                    enableExtensions: true,
                    customToolsFilePath: customToolsPath,
                    autoStartSessionBridge: true,
                    remotePublicHost: identity.relayHostname,
                    publicBasePath: identity.publicBasePath
                )
                let tunnelStatus = try await tunnel.startOfficialRelay(
                    localBindAddress: serverStatus.boundAddress,
                    identity: identity,
                    secret: secret
                )
                var prefs = RemoteMcpFixedDomainPreferences.load(from: preferencesStore)
                prefs.mode = .officialFreeRelay
                prefs.fixedLocalPort = fixedPort
                prefs.autoStartOnLaunch = remoteMcpAutoStartOnLaunch
                prefs.desiredActive = true
                prefs.save(to: preferencesStore)

                syncMcpServerStateFromController(refreshProcess: false)
                syncRemoteMcpTunnelStateFromController()
                mcpStatusMessage = "官方固定網域已連線：\(tunnelStatus.publicMcpEndpoint)"
            } catch {
                tunnel.stopProcessOnly()
                syncMcpServerStateFromController(refreshProcess: false)
                syncRemoteMcpTunnelStateFromController()
                remoteMcpErrorMessage = error.localizedDescription
            }
            return
        }

        // Custom Cloudflare Named Tunnel flow:
        // Auto-save draft tunnel token into Keychain if user pasted it and clicked start directly.
        if !remoteMcpTunnelTokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard saveCloudflareNamedTunnelToken() else { return }
        }

        guard saveRemoteMcpFixedDomainSettings() else { return }

        let normalizedHost = RemoteMcpTunnelController.normalizePublicHostname(remoteMcpFixedHostnameInput)
        guard RemoteMcpTunnelController.isValidPublicHostname(normalizedHost) else {
            remoteMcpErrorMessage = "請先填寫固定公開網域（例如 mcp.yourdomain.com）。"
            return
        }

        guard let secretValue = try? keychainStore.getSecret(for: .cloudflareNamedTunnelToken) else {
            remoteMcpErrorMessage = RemoteMcpTunnelError.missingTunnelToken.localizedDescription
            return
        }
        let tokenString = secretValue.exposeUTF8String().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tokenString.isEmpty else {
            remoteMcpErrorMessage = RemoteMcpTunnelError.missingTunnelToken.localizedDescription
            return
        }

        let fixedPort = UInt16(remoteMcpFixedPortInput.trimmingCharacters(in: .whitespacesAndNewlines))
            ?? RemoteMcpFixedDomainPreferences.defaultLocalPort
        let fixedBindAddr = "127.0.0.1:\(fixedPort)"

        do {
            let customToolsPath = customMcpToolRegistry.sharedFileURL?.path
            let serverStatus = try await mcpServerController.startHttpServer(
                port: fixedPort,
                dataDir: coreService.dataDirectoryPath,
                zeroAiConfigPath: coreService.zeroAiConfigPath,
                seedDemoTargets: false,
                enableExtensions: true,
                customToolsFilePath: customToolsPath,
                autoStartSessionBridge: true,
                remotePublicHost: normalizedHost
            )
            let tunnelStatus = try await tunnel.startNamedCloudflareTunnel(
                localBindAddress: serverStatus.boundAddress.isEmpty ? fixedBindAddr : serverStatus.boundAddress,
                publicHostname: normalizedHost,
                tunnelToken: tokenString
            )
            var prefs = RemoteMcpFixedDomainPreferences.load(from: preferencesStore)
            prefs.mode = .customCloudflareDomain
            prefs.fixedHostname = normalizedHost
            prefs.fixedLocalPort = fixedPort
            prefs.autoStartOnLaunch = remoteMcpAutoStartOnLaunch
            prefs.desiredActive = true
            prefs.save(to: preferencesStore)

            syncMcpServerStateFromController(refreshProcess: false)
            syncRemoteMcpTunnelStateFromController()
            mcpStatusMessage = "固定網域遠端隧道已啟動：\(tunnelStatus.publicMcpEndpoint)"
        } catch {
            tunnel.stopProcessOnly()
            syncMcpServerStateFromController(refreshProcess: false)
            syncRemoteMcpTunnelStateFromController()
            remoteMcpErrorMessage = error.localizedDescription
        }
    }

    /// Copies the active or configured fixed Remote MCP HTTPS endpoint URL to the pasteboard.
    @discardableResult
    public func copyRemoteMcpEndpointToPasteboard(_ pasteboard: NSPasteboard = .general) -> Bool {
        guard let endpoint = effectiveRemoteMcpFixedEndpoint, !endpoint.isEmpty else { return false }
        pasteboard.clearContents()
        let ok = pasteboard.setString(endpoint, forType: .string)
        if ok {
            mcpStatusMessage = "已複製固定遠端 MCP 端點網址。"
        }
        return ok
    }

    /// Copies the active OpenAI Secure MCP Tunnel ID to the pasteboard.
    @discardableResult
    public func copyRemoteMcpTunnelIdToPasteboard(_ pasteboard: NSPasteboard = .general) -> Bool {
        guard let tunnelID = remoteMcpTunnelID, !tunnelID.isEmpty else { return false }
        pasteboard.clearContents()
        let ok = pasteboard.setString(tunnelID, forType: .string)
        if ok {
            mcpStatusMessage = "已複製 OpenAI Tunnel ID。"
        }
        return ok
    }

    /// Copies the ChatGPT Codex `~/.codex/config.toml` TOML snippet to the clipboard.
    @discardableResult
    public func copyCodexTomlConfigToPasteboard(_ pasteboard: NSPasteboard = .general) -> Bool {
        guard let codex = mcpCodexTomlConfig else {
            mcpErrorMessage = "目前無法產生有效的 Codex TOML 設定。"
            mcpStatusMessage = nil
            return false
        }
        pasteboard.clearContents()
        let copied = pasteboard.setString(codex.tomlSnippet, forType: .string)
        if copied {
            mcpErrorMessage = nil
            mcpStatusMessage = "已複製 ChatGPT Codex TOML 設定。"
        } else {
            mcpErrorMessage = "無法寫入系統剪貼簿。"
            mcpStatusMessage = nil
        }
        return copied
    }

    /// Safely merges the generated MCP server entry into the selected local client's JSON config file
    /// (e.g., `~/.gemini/config/mcp_config.json` for Antigravity) without overwriting other servers.
    @discardableResult
    public func installMcpConfigForSelectedClient() -> Bool {
        guard mcpSelectedClient.supportsDirectLocalJsonInstall else {
            mcpErrorMessage = "\(mcpSelectedClient.displayName) 請使用「複製設定」或公開 HTTPS 端點於網頁介面貼上。"
            return false
        }
        guard let generated = mcpGeneratedConfig,
              let snippetData = generated.jsonSnippet.data(using: .utf8),
              let snippetObj = try? JSONSerialization.jsonObject(with: snippetData) as? [String: Any],
              let newServers = snippetObj[mcpSelectedClient.rootServersKey] as? [String: Any]
        else {
            mcpErrorMessage = "無法產生可寫入的 MCP 設定檔。"
            return false
        }

        let targetURL = mcpSelectedClient.expandedConfigFileURL
        let fm = FileManager.default
        do {
            let parentDir = targetURL.deletingLastPathComponent()
            if !fm.fileExists(atPath: parentDir.path) {
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
            }
            var rootDict: [String: Any] = [:]
            if fm.fileExists(atPath: targetURL.path),
               let existingData = try? Data(contentsOf: targetURL),
               !existingData.isEmpty,
               let parsed = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any]
            {
                rootDict = parsed
            }
            let rootKey = mcpSelectedClient.rootServersKey
            var mergedServers = (rootDict[rootKey] as? [String: Any]) ?? [:]
            for (key, value) in newServers {
                mergedServers[key] = value
            }
            rootDict[rootKey] = mergedServers

            let outData = try JSONSerialization.data(
                withJSONObject: rootDict,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            try outData.write(to: targetURL, options: .atomic)
            mcpErrorMessage = nil
            mcpStatusMessage = "已寫入 \(mcpSelectedClient.displayName) 設定檔（\(mcpSelectedClient.defaultConfigFilePath)）。"
            return true
        } catch {
            mcpErrorMessage = "寫入設定檔失敗：\(error.localizedDescription)"
            return false
        }
    }

    /// Convenience one-click toggle for the Settings -> 本機 MCP button.
    public func toggleLocalMcpServer() async {
        if isMcpServerRunning {
            stopLocalMcpServer()
        } else {
            _ = await startLocalMcpServer()
        }
    }

    /// Copies the generated zero-plaintext-token JSON snippet to the clipboard (or injected test pasteboard).
    @discardableResult
    public func copyGeneratedMcpConfigToPasteboard(_ pasteboard: NSPasteboard = .general) -> Bool {
        guard let generated = mcpGeneratedConfig else {
            mcpErrorMessage = "目前無法產生有效的 MCP 設定 JSON。"
            mcpStatusMessage = nil
            return false
        }
        pasteboard.clearContents()
        let copied = pasteboard.setString(generated.jsonSnippet, forType: .string)
        if copied {
            mcpErrorMessage = nil
            mcpStatusMessage = "已複製 \(generated.client.displayName) 設定。"
        } else {
            mcpErrorMessage = "無法寫入系統剪貼簿。"
            mcpStatusMessage = nil
        }
        return copied
    }

    private func syncMcpServerStateFromController(refreshProcess: Bool = true) {
        if refreshProcess {
            mcpServerController.refreshProcessState()
        }
        let nextRunning = mcpServerController.isRunning
        if isMcpServerRunning != nextRunning { isMcpServerRunning = nextRunning }

        let nextBound = mcpServerController.boundAddress
        if mcpBoundAddress != nextBound { mcpBoundAddress = nextBound }

        let nextTokenPath = mcpServerController.tokenFilePath
        if mcpTokenFilePath != nextTokenPath { mcpTokenFilePath = nextTokenPath }

        let nextPID = mcpServerController.serverPID
        if mcpServerPID != nextPID { mcpServerPID = nextPID }

        let nextKeychain = mcpServerController.keychainSyncSucceeded
        if mcpKeychainSynced != nextKeychain { mcpKeychainSynced = nextKeychain }

        let nextBridgeRunning = AuthenticatedSessionBridgeServer.shared.isRunning
        if isSessionBridgeRunning != nextBridgeRunning { isSessionBridgeRunning = nextBridgeRunning }

        let nextBridgeAddr = mcpServerController.sessionBridgeAddress
            ?? AuthenticatedSessionBridgeServer.shared.boundAddress
        if sessionBridgeAddress != nextBridgeAddr { sessionBridgeAddress = nextBridgeAddr }
    }

    private func syncRemoteMcpTunnelStateFromController() {
        let tunnel = RemoteMcpTunnelController.shared
        let nextRunning = tunnel.isRunning
        if isRemoteMcpTunnelRunning != nextRunning { isRemoteMcpTunnelRunning = nextRunning }

        let nextProvider = tunnel.activeProvider ?? tunnel.status?.provider
        if activeRemoteTunnelProvider != nextProvider { activeRemoteTunnelProvider = nextProvider }

        let nextEndpoint = tunnel.status?.publicMcpEndpoint
        if remoteMcpPublicEndpoint != nextEndpoint { remoteMcpPublicEndpoint = nextEndpoint }

        let nextTunnelID = tunnel.status?.tunnelID
        if remoteMcpTunnelID != nextTunnelID { remoteMcpTunnelID = nextTunnelID }

        let nextClients = tunnel.activeRemoteClientCount
        if activeRemoteClientCount != nextClients { activeRemoteClientCount = nextClients }

        if let activeProvider = nextProvider, selectedRemoteTunnelProvider != activeProvider {
            selectedRemoteTunnelProvider = activeProvider
        }
    }

    private func installRemoteMcpLiveObservers() {
        let tunnel = RemoteMcpTunnelController.shared
        let tunnelCancellable = tunnel.$isRunning
            .combineLatest(tunnel.$status, tunnel.$activeProvider, tunnel.$activeRemoteClientCount)
            .removeDuplicates { lhs, rhs in
                lhs.0 == rhs.0 && lhs.1 == rhs.1 && lhs.2 == rhs.2 && lhs.3 == rhs.3
            }
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _, _ in
                self?.syncRemoteMcpTunnelStateFromController()
            }
        combineSubscriptionBox.add(tunnelCancellable)

        let serverCancellable = mcpServerController.$isRunning
            .combineLatest(mcpServerController.$boundAddress, mcpServerController.$remotePublicHost)
            .removeDuplicates { lhs, rhs in
                lhs.0 == rhs.0 && lhs.1 == rhs.1 && lhs.2 == rhs.2
            }
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _ in
                // Avoid calling `refreshProcessState()` inside the publisher sink to eliminate RunLoop feedback loops.
                self?.syncMcpServerStateFromController(refreshProcess: false)
            }
        combineSubscriptionBox.add(serverCancellable)
    }

    // MARK: - Browser Bookmark & History Migration

    /// Scans local macOS profile directories for Brave, Chrome, Arc, and Safari without touching passwords or cookies.
    public func refreshMigrationProfiles() {
        detectedBrowserProfiles = migrationCoordinator.discoverProfiles()
        storedMigrationSnapshot = migrationCoordinator.loadStoreSnapshot()

        // Retained for existing API/test contracts; does NOT trigger `activeSafariPermissionError` on screen load.
        if let safariProfile = detectedBrowserProfiles.first(where: { $0.browser == .safari && $0.requiresFullDiskAccess }) {
            safariPermissionGuidance = BrowserMigrationError.fullDiskAccessGuidance(for: safariProfile.browser)
        } else {
            safariPermissionGuidance = nil
            activeSafariPermissionError = nil
        }
    }

    /// Imports bookmarks and history from a single detected browser profile off the main thread.
    @discardableResult
    public func migrateProfile(_ profile: DetectedBrowserProfile) async -> MigrationReport? {
        isMigrating = true
        migrationErrorMessage = nil
        migrationStatusMessage = nil
        if profile.browser == .safari {
            activeSafariPermissionError = nil
        }
        defer { isMigrating = false }

        do {
            let report = try await migrationCoordinator.migrate(profile: profile)
            appendOrReplaceMigrationReport(report)
            storedMigrationSnapshot = migrationCoordinator.loadStoreSnapshot()
            BookmarkHistoryBroadcast.postDidChange(center: notificationCenter)
            if profile.browser == .safari {
                safariPermissionGuidance = nil
                activeSafariPermissionError = nil
            }
            migrationStatusMessage =
                "已完成 \(profile.displayTitle) 匯入：書籤 \(report.importedBookmarksCount) 筆、歷史 \(report.importedHistoryCount) 筆（\(report.elapsedMilliseconds) ms）。"
            return report
        } catch let migrationError as BrowserMigrationError {
            handleMigrationError(migrationError)
            return nil
        } catch {
            migrationErrorMessage = error.localizedDescription
            return nil
        }
    }

    /// Imports bookmarks and history from all detected Brave, Chrome, Arc, and Safari profiles in one click.
    public func migrateAllDetectedProfiles() async {
        isMigrating = true
        migrationErrorMessage = nil
        migrationStatusMessage = nil
        activeSafariPermissionError = nil
        defer { isMigrating = false }

        let outcomes = await migrationCoordinator.migrateAllAvailable()
        var succeededCount = 0
        var totalBookmarks = 0
        var totalDeduplicated = 0
        var totalHistory = 0
        var totalElapsedMs = 0
        var errorSummaries: [String] = []

        for outcome in outcomes {
            switch outcome {
            case .success(let report):
                succeededCount += 1
                totalBookmarks += report.importedBookmarksCount
                totalDeduplicated += report.deduplicatedBookmarksCount
                totalHistory += report.importedHistoryCount
                totalElapsedMs += report.elapsedMilliseconds
                appendOrReplaceMigrationReport(report)
            case .failure(let migrationError):
                handleMigrationError(migrationError)
                if case .fullDiskAccessRequired = migrationError {
                    // Displayed cleanly in `activeSafariPermissionError` with dismiss button; avoid duplicate error text.
                } else {
                    errorSummaries.append(migrationError.localizedDescription)
                }
            }
        }

        detectedBrowserProfiles = migrationCoordinator.discoverProfiles()
        storedMigrationSnapshot = migrationCoordinator.loadStoreSnapshot()
        if succeededCount > 0 {
            BookmarkHistoryBroadcast.postDidChange(center: notificationCenter)
        }

        if succeededCount > 0 {
            migrationStatusMessage =
                "已完成 \(succeededCount) 個設定檔匯入：書籤 \(totalBookmarks) 筆（去重 \(totalDeduplicated) 筆）、歷史 \(totalHistory) 筆（\(totalElapsedMs) ms）。"
        }

        if !errorSummaries.isEmpty {
            migrationErrorMessage = errorSummaries.joined(separator: "\n")
        }
    }

    private func appendOrReplaceMigrationReport(_ report: MigrationReport) {
        if let idx = migrationReports.firstIndex(where: {
            $0.browser == report.browser && $0.profileName == report.profileName
        }) {
            migrationReports[idx] = report
        } else {
            migrationReports.append(report)
        }
    }

    private func handleMigrationError(_ error: BrowserMigrationError) {
        if case .fullDiskAccessRequired(_, _, let guidance) = error {
            safariPermissionGuidance = guidance
            activeSafariPermissionError = guidance
        }
        migrationErrorMessage = error.localizedDescription
    }
}

/// Non-isolated RAII wrapper removing `NotificationCenter` observers cleanly under Swift 6 concurrency.
private final class SettingsNotificationObserverBox: @unchecked Sendable {
    private let lock = NSLock()
    private let center: NotificationCenter
    private var tokens: [NSObjectProtocol] = []

    init(center: NotificationCenter = .default) {
        self.center = center
    }

    func add(_ token: NSObjectProtocol) {
        lock.lock()
        tokens.append(token)
        lock.unlock()
    }

    deinit {
        lock.lock()
        let current = tokens
        tokens.removeAll()
        lock.unlock()
        for token in current {
            center.removeObserver(token)
        }
    }
}

/// Non-isolated RAII holder cancelling Combine subscriptions cleanly under Swift 6 concurrency.
private final class SettingsCombineSubscriptionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancellables: [AnyCancellable] = []

    func add(_ cancellable: AnyCancellable) {
        lock.lock()
        cancellables.append(cancellable)
        lock.unlock()
    }

    deinit {
        lock.lock()
        let current = cancellables
        cancellables.removeAll()
        lock.unlock()
        for cancellable in current {
            cancellable.cancel()
        }
    }
}
