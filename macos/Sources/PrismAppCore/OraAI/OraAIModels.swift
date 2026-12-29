import Combine
import Foundation
import PrismCoreService
import PrismSecurity

// ============================================================================
// Project Prism for macOS — Ora AI Models, Config Store & Zero-AI Protection
// ============================================================================
// Pure Swift 6 domain types and non-secret preference persistence for Ora AI.
// Security invariant:
// - ALL API keys and OAuth tokens are stored/read EXCLUSIVELY through macOS Keychain
//   (`PrismKeychainStore` / `SecretKeyIdentifier`).
// - NEVER persist secrets to UserDefaults, JSON, SQLite, or logs.

/// Supported AI inference providers in Ora AI, mapped 1:1 to existing Project Prism
/// Keychain identifiers and Settings -> AI 引擎與金鑰 configuration.
public enum OraAIProvider: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case openRouter = "openrouter"
    case openAI = "openai"
    case anthropic = "anthropic"
    case gemini = "gemini"
    case deepSeek = "deepseek"
    case groq = "groq"
    case ollama = "ollama"
    case customOpenAICompatible = "custom_openai"

    public var id: String { rawValue }

    /// Concise provider name for UI pickers and headers.
    public var displayName: String {
        switch self {
        case .openRouter:
            return "OpenRouter"
        case .openAI:
            return "OpenAI"
        case .anthropic:
            return "Anthropic"
        case .gemini:
            return "Google Gemini"
        case .deepSeek:
            return "DeepSeek"
        case .groq:
            return "Groq"
        case .ollama:
            return "Ollama (本機)"
        case .customOpenAICompatible:
            return "自訂 OpenAI 相容"
        }
    }

    /// Short description of the provider's connection model.
    public var subtitle: String {
        switch self {
        case .openRouter:
            return "免費與多供應商模型入口"
        case .openAI:
            return "OpenAI API"
        case .anthropic:
            return "Anthropic Claude API"
        case .gemini:
            return "Google Gemini API"
        case .deepSeek:
            return "DeepSeek API"
        case .groq:
            return "Groq API"
        case .ollama:
            return "本機端點，無需金鑰"
        case .customOpenAICompatible:
            return "自訂 /v1/chat/completions 端點"
        }
    }

    /// Placeholder text for Keychain key entry fields.
    public var keyPlaceholder: String {
        switch self {
        case .openRouter:
            return "sk-or-v1-..."
        case .openAI:
            return "sk-..."
        case .anthropic:
            return "sk-ant-..."
        case .gemini:
            return "AIza..."
        case .deepSeek:
            return "sk-..."
        case .groq:
            return "gsk_..."
        case .ollama:
            return "本機端點無需金鑰"
        case .customOpenAICompatible:
            return "選填 Bearer Token"
        }
    }

    /// Canonical macOS Keychain identifier shared with `SettingsViewModel` and `PrismSecurity`.
    public var secretKeyIdentifier: SecretKeyIdentifier? {
        switch self {
        case .openRouter:
            return .openRouterOAuthToken
        case .openAI:
            return .openAiApiKey
        case .anthropic:
            return .anthropicApiKey
        case .gemini:
            return .geminiApiKey
        case .deepSeek:
            return .deepSeekApiKey
        case .groq:
            return .groqApiKey
        case .ollama:
            return nil
        case .customOpenAICompatible:
            return .customProvider("ora_ai_custom")
        }
    }

    /// Whether an API key MUST exist in Keychain before dispatching a request.
    public var requiresAPIKey: Bool {
        switch self {
        case .ollama, .customOpenAICompatible:
            return false
        case .openRouter, .openAI, .anthropic, .gemini, .deepSeek, .groq:
            return true
        }
    }

    /// Whether this provider runs locally by default with zero cloud data retention.
    public var isLocalProvider: Bool {
        self == .ollama
    }

    /// Default HTTP API base URL matching `crates/prism-router/src/types.rs` and official specs.
    public var defaultBaseURL: String {
        switch self {
        case .openRouter:
            return "https://openrouter.ai/api/v1"
        case .openAI:
            return "https://api.openai.com/v1"
        case .anthropic:
            return "https://api.anthropic.com/v1"
        case .gemini:
            return "https://generativelanguage.googleapis.com/v1beta"
        case .deepSeek:
            return "https://api.deepseek.com/v1"
        case .groq:
            return "https://api.groq.com/openai/v1"
        case .ollama:
            return OraAIConfigStore.defaultOllamaEndpoint
        case .customOpenAICompatible:
            return "http://127.0.0.1:1234/v1"
        }
    }

    /// Default model identifier selected when switching to this provider.
    public var defaultModelID: String {
        switch self {
        case .openRouter:
            return OraAIModelCatalog.defaultOpenRouterFreeModelID
        case .openAI:
            return "gpt-4o-mini"
        case .anthropic:
            return "claude-3-5-sonnet-latest"
        case .gemini:
            return "gemini-2.5-flash"
        case .deepSeek:
            return "deepseek-chat"
        case .groq:
            return "llama-3.3-70b-versatile"
        case .ollama:
            return "llama3.2"
        case .customOpenAICompatible:
            return "local-model"
        }
    }

    /// All providers that hold an optional or required Keychain entry.
    public static let keyManagedProviders: [OraAIProvider] = [
        .openRouter,
        .openAI,
        .anthropic,
        .gemini,
        .deepSeek,
        .groq,
        .customOpenAICompatible,
    ]
}

/// Selectable model descriptor for Ora AI model pickers (sidebar and settings).
public struct OraAIModelOption: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let displayName: String
    public let provider: OraAIProvider
    public let isFree: Bool
    public let contextLength: Int?
    public let modelDescription: String?

    public init(
        id: String,
        displayName: String,
        provider: OraAIProvider,
        isFree: Bool = false,
        contextLength: Int? = nil,
        modelDescription: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.provider = provider
        self.isFree = isFree
        self.contextLength = contextLength
        self.modelDescription = modelDescription
    }

    /// Formatted context window label (e.g. `128K`), when known.
    public var formattedContextLength: String? {
        guard let contextLength, contextLength > 0 else { return nil }
        if contextLength >= 1_000_000 {
            let millions = Double(contextLength) / 1_000_000.0
            return String(format: "%.1fM", millions)
        }
        if contextLength >= 1_000 {
            return "\(contextLength / 1_000)K"
        }
        return "\(contextLength)"
    }
}

/// Built-in curated model catalogs, aligned with `crates/prism-router/src/router.rs`
/// (`DEFAULT_OPENROUTER_FREE_MODELS`) and each supported provider's current models.
public enum OraAIModelCatalog: Sendable {
    public static let defaultOpenRouterFreeModelID = "meta-llama/llama-3.3-70b-instruct:free"

    /// Curated reliable OpenRouter `:free` models used immediately at cold start
    /// and as a graceful fallback whenever `/api/v1/models` cannot be reached.
    public static let builtInOpenRouterFreeModels: [OraAIModelOption] = [
        OraAIModelOption(
            id: "meta-llama/llama-3.3-70b-instruct:free",
            displayName: "Llama 3.3 70B Instruct (Free)",
            provider: .openRouter,
            isFree: true,
            contextLength: 131_072
        ),
        OraAIModelOption(
            id: "google/gemma-3-27b-it:free",
            displayName: "Gemma 3 27B IT (Free)",
            provider: .openRouter,
            isFree: true,
            contextLength: 131_072
        ),
        OraAIModelOption(
            id: "qwen/qwen-2.5-72b-instruct:free",
            displayName: "Qwen 2.5 72B Instruct (Free)",
            provider: .openRouter,
            isFree: true,
            contextLength: 131_072
        ),
        OraAIModelOption(
            id: "deepseek/deepseek-r1:free",
            displayName: "DeepSeek R1 (Free)",
            provider: .openRouter,
            isFree: true,
            contextLength: 163_840
        ),
        OraAIModelOption(
            id: "mistralai/mistral-small-3.1-24b-instruct:free",
            displayName: "Mistral Small 3.1 24B (Free)",
            provider: .openRouter,
            isFree: true,
            contextLength: 128_000
        ),
        OraAIModelOption(
            id: "qwen/qwen3-coder:free",
            displayName: "Qwen3 Coder (Free)",
            provider: .openRouter,
            isFree: true,
            contextLength: 262_144
        ),
        OraAIModelOption(
            id: "nvidia/nemotron-nano-9b-v2:free",
            displayName: "NVIDIA Nemotron Nano 9B v2 (Free)",
            provider: .openRouter,
            isFree: true,
            contextLength: 128_000
        ),
    ]

    /// Built-in model presets for non-OpenRouter providers (users can always set a custom Model ID).
    public static func builtInModels(for provider: OraAIProvider) -> [OraAIModelOption] {
        switch provider {
        case .openRouter:
            return builtInOpenRouterFreeModels
        case .openAI:
            return [
                OraAIModelOption(id: "gpt-4o-mini", displayName: "GPT-4o mini", provider: .openAI, contextLength: 128_000),
                OraAIModelOption(id: "gpt-4o", displayName: "GPT-4o", provider: .openAI, contextLength: 128_000),
                OraAIModelOption(id: "gpt-4.1-mini", displayName: "GPT-4.1 mini", provider: .openAI, contextLength: 1_047_576),
                OraAIModelOption(id: "o4-mini", displayName: "o4-mini", provider: .openAI, contextLength: 200_000),
            ]
        case .anthropic:
            return [
                OraAIModelOption(id: "claude-3-5-sonnet-latest", displayName: "Claude 3.5 Sonnet", provider: .anthropic, contextLength: 200_000),
                OraAIModelOption(id: "claude-3-5-haiku-latest", displayName: "Claude 3.5 Haiku", provider: .anthropic, contextLength: 200_000),
                OraAIModelOption(id: "claude-3-7-sonnet-latest", displayName: "Claude 3.7 Sonnet", provider: .anthropic, contextLength: 200_000),
            ]
        case .gemini:
            return [
                OraAIModelOption(id: "gemini-2.5-flash", displayName: "Gemini 2.5 Flash", provider: .gemini, contextLength: 1_048_576),
                OraAIModelOption(id: "gemini-2.5-pro", displayName: "Gemini 2.5 Pro", provider: .gemini, contextLength: 1_048_576),
                OraAIModelOption(id: "gemini-2.0-flash", displayName: "Gemini 2.0 Flash", provider: .gemini, contextLength: 1_048_576),
            ]
        case .deepSeek:
            return [
                OraAIModelOption(id: "deepseek-chat", displayName: "DeepSeek Chat", provider: .deepSeek, contextLength: 64_000),
                OraAIModelOption(id: "deepseek-reasoner", displayName: "DeepSeek Reasoner (R1)", provider: .deepSeek, contextLength: 64_000),
            ]
        case .groq:
            return [
                OraAIModelOption(id: "llama-3.3-70b-versatile", displayName: "Llama 3.3 70B Versatile", provider: .groq, contextLength: 128_000),
                OraAIModelOption(id: "llama-3.1-8b-instant", displayName: "Llama 3.1 8B Instant", provider: .groq, contextLength: 128_000),
                OraAIModelOption(id: "qwen-qwq-32b", displayName: "Qwen QwQ 32B", provider: .groq, contextLength: 128_000),
            ]
        case .ollama:
            return [
                OraAIModelOption(id: "llama3.2", displayName: "Llama 3.2 (Local)", provider: .ollama, isFree: true),
                OraAIModelOption(id: "qwen2.5:14b", displayName: "Qwen 2.5 14B (Local)", provider: .ollama, isFree: true),
                OraAIModelOption(id: "gemma3:12b", displayName: "Gemma 3 12B (Local)", provider: .ollama, isFree: true),
                OraAIModelOption(id: "deepseek-r1:8b", displayName: "DeepSeek R1 8B (Local)", provider: .ollama, isFree: true),
            ]
        case .customOpenAICompatible:
            return [
                OraAIModelOption(id: "local-model", displayName: "Custom Model", provider: .customOpenAICompatible),
            ]
        }
    }
}

/// Role of a single Ora AI chat message.
public enum OraAIMessageRole: String, Codable, Hashable, Sendable {
    case system
    case user
    case assistant
}

/// A single message inside an Ora AI conversation.
public struct OraAIMessage: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let role: OraAIMessageRole
    public var content: String
    public let timestamp: Date
    public var modelID: String?
    public var provider: OraAIProvider?
    public var attachedPageTitle: String?
    public var isError: Bool
    public var toolExecutions: [OraAIToolExecutionRecord]

    public init(
        id: UUID = UUID(),
        role: OraAIMessageRole,
        content: String,
        timestamp: Date = Date(),
        modelID: String? = nil,
        provider: OraAIProvider? = nil,
        attachedPageTitle: String? = nil,
        isError: Bool = false,
        toolExecutions: [OraAIToolExecutionRecord] = []
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.timestamp = timestamp
        self.modelID = modelID
        self.provider = provider
        self.attachedPageTitle = attachedPageTitle
        self.isError = isError
        self.toolExecutions = toolExecutions
    }

    private enum CodingKeys: String, CodingKey {
        case id, role, content, timestamp, modelID, provider, attachedPageTitle, isError, toolExecutions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.role = try container.decode(OraAIMessageRole.self, forKey: .role)
        self.content = try container.decode(String.self, forKey: .content)
        self.timestamp = try container.decode(Date.self, forKey: .timestamp)
        self.modelID = try container.decodeIfPresent(String.self, forKey: .modelID)
        self.provider = try container.decodeIfPresent(OraAIProvider.self, forKey: .provider)
        self.attachedPageTitle = try container.decodeIfPresent(String.self, forKey: .attachedPageTitle)
        self.isError = try container.decodeIfPresent(Bool.self, forKey: .isError) ?? false
        self.toolExecutions = try container.decodeIfPresent([OraAIToolExecutionRecord].self, forKey: .toolExecutions) ?? []
    }
}

/// A persisted Ora AI chat session supporting multi-conversation switching.
public struct OraAIConversation: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date
    public var messages: [OraAIMessage]
    public var provider: OraAIProvider
    public var modelID: String

    public init(
        id: UUID = UUID(),
        title: String = "新對話",
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        messages: [OraAIMessage] = [],
        provider: OraAIProvider = .openRouter,
        modelID: String = OraAIModelCatalog.defaultOpenRouterFreeModelID
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.messages = messages
        self.provider = provider
        self.modelID = modelID
    }
}

/// Snapshot of the active browser tab passed into Ora AI when page context attachment is enabled.
public struct OraAIPageContext: Equatable, Hashable, Sendable {
    public let url: String
    public let title: String
    public let markdownExcerpt: String

    public init(url: String, title: String, markdownExcerpt: String) {
        self.url = url
        self.title = title
        self.markdownExcerpt = markdownExcerpt
    }

    /// Formats the page context into a bounded prompt block (capped to prevent excessive token usage).
    public func formattedPromptBlock(maxCharacters: Int = 12_000) -> String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBody = markdownExcerpt.trimmingCharacters(in: .whitespacesAndNewlines)
        let clippedBody: String
        if trimmedBody.count > maxCharacters {
            clippedBody = String(trimmedBody.prefix(maxCharacters)) + "\n...(內容已依長度上限截斷)"
        } else {
            clippedBody = trimmedBody
        }

        return """
        [目前網頁上下文]
        標題：\(trimmedTitle.isEmpty ? "(無標題)" : trimmedTitle)
        網址：\(trimmedURL)
        內容摘要：
        \(clippedBody)
        """
    }
}

/// Quick action prompts shown in the Ora AI sidebar when page context is available.
public enum OraAIQuickAction: String, CaseIterable, Identifiable, Sendable {
    case summarizePage
    case extractKeyPoints
    case translateToTraditionalChinese

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .summarizePage:
            return "摘要此頁"
        case .extractKeyPoints:
            return "重點整理"
        case .translateToTraditionalChinese:
            return "翻譯為繁中"
        }
    }

    public var promptText: String {
        switch self {
        case .summarizePage:
            return "請根據附帶的目前網頁內容，提供簡潔清楚的摘要。"
        case .extractKeyPoints:
            return "請將附帶的目前網頁整理成條列式重點與關鍵結論。"
        case .translateToTraditionalChinese:
            return "請將附帶的目前網頁核心內容翻譯為自然流暢的繁體中文。"
        }
    }
}

/// Non-secret user preferences snapshot for Ora AI.
/// Strictly excludes all API keys and OAuth tokens.
public struct OraAISettingsSnapshot: Equatable, Codable, Sendable {
    public static let defaultTemperature: Double = 0.7
    public static let minTemperature: Double = 0.0
    public static let maxTemperature: Double = 2.0
    public static let defaultSystemPrompt: String =
        "你是內建於 Project Prism 瀏覽器的 Ora AI 助理。回答精準、簡潔、直接切中重點；若使用者附帶網頁內容，請嚴格依據頁面事實作答，不編造未出現的資訊。"

    public var selectedProvider: OraAIProvider
    public var selectedModelID: String
    public var customModelID: String
    public var temperature: Double
    public var systemPrompt: String
    public var includePageContextByDefault: Bool
    public var respectZeroAIDomains: Bool
    public var ollamaEndpoint: String
    public var customOpenAIEndpoint: String

    public init(
        selectedProvider: OraAIProvider = .openRouter,
        selectedModelID: String = OraAIModelCatalog.defaultOpenRouterFreeModelID,
        customModelID: String = "",
        temperature: Double = OraAISettingsSnapshot.defaultTemperature,
        systemPrompt: String = OraAISettingsSnapshot.defaultSystemPrompt,
        includePageContextByDefault: Bool = true,
        respectZeroAIDomains: Bool = true,
        ollamaEndpoint: String = OraAIConfigStore.defaultOllamaEndpoint,
        customOpenAIEndpoint: String = OraAIProvider.customOpenAICompatible.defaultBaseURL
    ) {
        self.selectedProvider = selectedProvider
        self.selectedModelID = selectedModelID
        self.customModelID = customModelID
        self.temperature = min(max(temperature, Self.minTemperature), Self.maxTemperature)
        self.systemPrompt = systemPrompt
        self.includePageContextByDefault = includePageContextByDefault
        self.respectZeroAIDomains = respectZeroAIDomains
        self.ollamaEndpoint = ollamaEndpoint
        self.customOpenAIEndpoint = customOpenAIEndpoint
    }

    /// Effective model ID actually dispatched to the provider (`customModelID` takes precedence when non-empty).
    public var effectiveModelID: String {
        let custom = customModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty {
            return custom
        }
        let selected = selectedModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        return selected.isEmpty ? selectedProvider.defaultModelID : selected
    }
}

/// Deterministic Zero-AI sensitive domain guard aligned with `contracts/security/zero_ai_domains.toml`.
/// Ensures Ora AI never reads or transmits sensitive financial, password vault, healthcare,
/// or government pages when Zero-AI protection is active.
public struct OraAIZeroAIDomainGuard: Sendable, Equatable {
    /// Canonical sensitive domain patterns mirrored from `contracts/security/zero_ai_domains.toml`.
    public static let defaultPatterns: [String] = [
        // Banking & Payments
        "*.chase.com",
        "*.bankofamerica.com",
        "*.wellsfargo.com",
        "*.citibank.com",
        "*.hsbc.com",
        "*.cathaybk.com.tw",
        "*.esunbank.com.tw",
        "*.ctbcbank.com",
        "*.fubon.com",
        "*.paypal.com",
        "*.stripe.com/dashboard*",
        // Password Managers & Identity Vaults
        "*.1password.com",
        "*.bitwarden.com",
        "*.dashlane.com",
        // Healthcare & Medical Portals
        "*.mychart.org",
        "*.nhi.gov.tw",
        // Government & Tax Portals
        "*.irs.gov",
        "*.etax.nat.gov.tw",
    ]

    public let patterns: [String]

    public init(patterns: [String] = OraAIZeroAIDomainGuard.defaultPatterns) {
        self.patterns = patterns
    }

    /// Evaluates whether a page URL is blocked from being sent to AI under the active policy.
    public func isBlocked(
        url rawURL: String,
        policy: SecurityPolicyConfig = .safeDefault
    ) -> Bool {
        guard policy.zeroAiDomainsEnabled else {
            return false
        }
        guard let components = URLComponents(string: rawURL),
              let host = components.host?.lowercased(),
              !host.isEmpty
        else {
            return false
        }
        let path = components.path.lowercased()

        // Respect explicit human-authorized allowlist entries from macOS Settings -> Security.
        for allowEntry in policy.userAllowlistDomains {
            if Self.matches(host: host, path: path, pattern: allowEntry) {
                return false
            }
        }

        for pattern in patterns {
            if Self.matches(host: host, path: path, pattern: pattern) {
                return true
            }
        }
        return false
    }

    private static func matches(host: String, path: String, pattern rawPattern: String) -> Bool {
        let trimmed = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return false }

        let hostPattern: String
        let pathPattern: String?
        if let slashIndex = trimmed.firstIndex(of: "/") {
            hostPattern = String(trimmed[..<slashIndex])
            pathPattern = String(trimmed[slashIndex...])
        } else {
            hostPattern = trimmed
            pathPattern = nil
        }

        let hostMatches: Bool
        if hostPattern.hasPrefix("*.") {
            let suffix = String(hostPattern.dropFirst(2))
            hostMatches = host == suffix || host.hasSuffix(".\(suffix)")
        } else {
            hostMatches = host == hostPattern
        }

        guard hostMatches else { return false }
        guard let pathPattern else { return true }

        if pathPattern.hasSuffix("*") {
            let prefix = String(pathPattern.dropLast())
            return path.hasPrefix(prefix)
        }
        return path == pathPattern
    }
}

/// Cross-window broadcast notifications synchronizing Ora AI configuration, conversations,
/// and macOS Keychain API key status between Sidebar and Settings panels.
public enum OraAIBroadcast {
    public static let didChangeConfigNotification = Notification.Name(
        "com.projectprism.browser.oraAI.configDidChange"
    )
    public static let didChangeKeychainStatusNotification = Notification.Name(
        "com.projectprism.browser.oraAI.keychainStatusDidChange"
    )
    public static let didClearConversationsNotification = Notification.Name(
        "com.projectprism.browser.oraAI.conversationsDidClear"
    )
    public static let didChangeMcpServersNotification = Notification.Name(
        "com.projectprism.browser.oraAI.mcpServersDidChange"
    )

    public static func postConfigChanged(center: NotificationCenter = .default) {
        center.post(name: didChangeConfigNotification, object: nil)
    }

    public static func postKeychainStatusChanged(center: NotificationCenter = .default) {
        center.post(name: didChangeKeychainStatusNotification, object: nil)
    }

    public static func postConversationsCleared(center: NotificationCenter = .default) {
        center.post(name: didClearConversationsNotification, object: nil)
    }

    public static func postMcpServersChanged(center: NotificationCenter = .default) {
        center.post(name: didChangeMcpServersNotification, object: nil)
    }
}

/// Safe RAII wrapper releasing `NotificationCenter` observers cleanly under Swift 6 concurrency.
final class OraAINotificationObserverBox: @unchecked Sendable {
    private let center: NotificationCenter
    private let token: NSObjectProtocol

    init(
        center: NotificationCenter,
        name: Notification.Name,
        handler: @escaping @Sendable (Notification) -> Void
    ) {
        self.center = center
        self.token = center.addObserver(forName: name, object: nil, queue: .main, using: handler)
    }

    deinit {
        center.removeObserver(token)
    }
}

/// Persistent store for Ora AI non-secret preferences, cached OpenRouter `:free` model catalog,
/// and conversation history.
///
/// Security guarantee:
/// - All API keys and OAuth tokens are read and written EXCLUSIVELY via `PrismKeychainStore`.
/// - `UserDefaults` ONLY stores non-sensitive preferences (selected provider, model ID,
///   endpoint URLs without credentials, cached free model metadata, and conversation history).
@MainActor
public final class OraAIConfigStore: ObservableObject {
    public enum Keys {
        public static let selectedProvider = "com.projectprism.browser.oraAI.selectedProvider"
        public static let selectedModelID = "com.projectprism.browser.oraAI.selectedModelID"
        public static let customModelID = "com.projectprism.browser.oraAI.customModelID"
        public static let temperature = "com.projectprism.browser.oraAI.temperature"
        public static let systemPrompt = "com.projectprism.browser.oraAI.systemPrompt"
        public static let includePageContext = "com.projectprism.browser.oraAI.includePageContext"
        public static let respectZeroAIDomains = "com.projectprism.browser.oraAI.respectZeroAIDomains"
        public static let customOpenAIEndpoint = "com.projectprism.browser.oraAI.customOpenAIEndpoint"
        public static let cachedOpenRouterFreeModels = "com.projectprism.browser.oraAI.cachedOpenRouterFreeModels"
        public static let cachedOpenRouterFreeModelsUpdatedAt = "com.projectprism.browser.oraAI.cachedOpenRouterFreeModelsUpdatedAt"
        public static let conversations = "com.projectprism.browser.oraAI.conversations.v1"
        /// Shared directly with `SettingsViewModel` so Ollama endpoint stays synchronized.
        public static let sharedOllamaEndpoint = "com.projectprism.browser.ollamaEndpoint"
    }

    /// Canonical default Ollama endpoint matching `SettingsViewModel.defaultOllamaEndpoint`.
    public nonisolated static let defaultOllamaEndpoint = "http://127.0.0.1:11434"

    /// Process-wide shared store backed by `UserDefaults.standard` and production macOS Keychain.
    public static let shared = OraAIConfigStore()

    private static let maxPersistedConversations = 30
    private static let maxMessagesPerConversation = 200

    public let keychainStore: PrismKeychainStore
    private let userDefaults: UserDefaults?
    private let notificationCenter: NotificationCenter
    private var observerBoxes: [OraAINotificationObserverBox] = []

    @Published public private(set) var settings: OraAISettingsSnapshot
    @Published public private(set) var openRouterFreeModels: [OraAIModelOption]
    @Published public private(set) var freeModelsLastUpdated: Date?
    @Published public private(set) var configuredProviders: Set<OraAIProvider> = []
    @Published public private(set) var conversations: [OraAIConversation] = []

    public init(
        keychainStore: PrismKeychainStore = .system(),
        userDefaults: UserDefaults? = .standard,
        notificationCenter: NotificationCenter = .default
    ) {
        self.keychainStore = keychainStore
        self.userDefaults = userDefaults
        self.notificationCenter = notificationCenter

        let loadedSettings = Self.loadSettings(from: userDefaults)
        self.settings = loadedSettings

        let (cachedModels, updatedAt) = Self.loadCachedFreeModels(from: userDefaults)
        self.openRouterFreeModels = cachedModels.isEmpty
            ? OraAIModelCatalog.builtInOpenRouterFreeModels
            : cachedModels
        self.freeModelsLastUpdated = updatedAt
        self.conversations = Self.loadConversations(from: userDefaults)

        refreshKeychainStatuses()
        installObservers()
    }

    // MARK: - Selection & Preference Mutations

    public func setSelectedProvider(_ provider: OraAIProvider, resetModelToDefault: Bool = true) {
        settings.selectedProvider = provider
        if resetModelToDefault {
            settings.selectedModelID = defaultModelID(for: provider)
        }
        persistSettings()
        OraAIBroadcast.postConfigChanged(center: notificationCenter)
    }

    public func setSelectedModel(provider: OraAIProvider, modelID: String) {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        settings.selectedProvider = provider
        settings.selectedModelID = trimmed
        settings.customModelID = ""
        persistSettings()
        OraAIBroadcast.postConfigChanged(center: notificationCenter)
    }

    public func setCustomModelID(_ rawModelID: String) {
        settings.customModelID = rawModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        persistSettings()
        OraAIBroadcast.postConfigChanged(center: notificationCenter)
    }

    public func setTemperature(_ value: Double) {
        let clamped = min(max(value, OraAISettingsSnapshot.minTemperature), OraAISettingsSnapshot.maxTemperature)
        settings.temperature = clamped
        persistSettings()
        OraAIBroadcast.postConfigChanged(center: notificationCenter)
    }

    public func setSystemPrompt(_ prompt: String) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.systemPrompt = trimmed.isEmpty ? OraAISettingsSnapshot.defaultSystemPrompt : trimmed
        persistSettings()
        OraAIBroadcast.postConfigChanged(center: notificationCenter)
    }

    public func setIncludePageContextByDefault(_ enabled: Bool) {
        settings.includePageContextByDefault = enabled
        persistSettings()
        OraAIBroadcast.postConfigChanged(center: notificationCenter)
    }

    public func setRespectZeroAIDomains(_ enabled: Bool) {
        settings.respectZeroAIDomains = enabled
        persistSettings()
        OraAIBroadcast.postConfigChanged(center: notificationCenter)
    }

    @discardableResult
    public func saveOllamaEndpoint(_ rawEndpoint: String) -> Bool {
        guard let sanitized = Self.sanitizeEndpointURL(rawEndpoint) else {
            return false
        }
        settings.ollamaEndpoint = sanitized
        userDefaults?.set(sanitized, forKey: Keys.sharedOllamaEndpoint)
        OraAIBroadcast.postConfigChanged(center: notificationCenter)
        return true
    }

    @discardableResult
    public func saveCustomOpenAIEndpoint(_ rawEndpoint: String) -> Bool {
        guard let sanitized = Self.sanitizeEndpointURL(rawEndpoint) else {
            return false
        }
        settings.customOpenAIEndpoint = sanitized
        userDefaults?.set(sanitized, forKey: Keys.customOpenAIEndpoint)
        OraAIBroadcast.postConfigChanged(center: notificationCenter)
        return true
    }

    /// Updates cached OpenRouter `:free` models after a successful live fetch.
    public func updateOpenRouterFreeModels(_ models: [OraAIModelOption], fetchedAt: Date = Date()) {
        guard !models.isEmpty else { return }
        openRouterFreeModels = models
        freeModelsLastUpdated = fetchedAt
        if let defaults = userDefaults,
           let encoded = try? JSONEncoder().encode(models) {
            defaults.set(encoded, forKey: Keys.cachedOpenRouterFreeModels)
            defaults.set(fetchedAt.timeIntervalSince1970, forKey: Keys.cachedOpenRouterFreeModelsUpdatedAt)
        }
        OraAIBroadcast.postConfigChanged(center: notificationCenter)
    }

    /// Returns available models for the given provider (combining live/cached OpenRouter `:free` pool).
    public func availableModels(for provider: OraAIProvider) -> [OraAIModelOption] {
        switch provider {
        case .openRouter:
            return openRouterFreeModels.isEmpty
                ? OraAIModelCatalog.builtInOpenRouterFreeModels
                : openRouterFreeModels
        default:
            return OraAIModelCatalog.builtInModels(for: provider)
        }
    }

    /// Returns the base URL currently configured for a provider.
    public func baseURL(for provider: OraAIProvider) -> String {
        switch provider {
        case .ollama:
            return Self.sanitizeEndpointURL(settings.ollamaEndpoint) ?? provider.defaultBaseURL
        case .customOpenAICompatible:
            return Self.sanitizeEndpointURL(settings.customOpenAIEndpoint) ?? provider.defaultBaseURL
        default:
            return provider.defaultBaseURL
        }
    }

    public func defaultModelID(for provider: OraAIProvider) -> String {
        if provider == .openRouter, let first = openRouterFreeModels.first {
            return first.id
        }
        return provider.defaultModelID
    }

    // MARK: - Keychain Secret Access (Zero Plaintext On Disk)

    /// Refreshes which providers currently have keys stored in macOS Keychain.
    public func refreshKeychainStatuses() {
        var present = Set<OraAIProvider>()
        for provider in OraAIProvider.allCases {
            guard let identifier = provider.secretKeyIdentifier else {
                present.insert(provider)
                continue
            }
            if (try? keychainStore.hasSecret(for: identifier)) == true {
                present.insert(provider)
            }
        }
        configuredProviders = present
    }

    /// Returns `true` when the provider either requires no key (Ollama) or has a key in macOS Keychain.
    public func isProviderReady(_ provider: OraAIProvider) -> Bool {
        if !provider.requiresAPIKey {
            return true
        }
        return configuredProviders.contains(provider)
    }

    /// Returns `true` strictly when a Keychain secret is present for the provider.
    public func hasStoredAPIKey(for provider: OraAIProvider) -> Bool {
        guard let identifier = provider.secretKeyIdentifier else { return false }
        return (try? keychainStore.hasSecret(for: identifier)) ?? false
    }

    /// Reads the provider's redacted secret directly from macOS Keychain without caching it on disk.
    public func loadAPIKey(for provider: OraAIProvider) throws -> RedactedSecretValue? {
        guard let identifier = provider.secretKeyIdentifier else { return nil }
        return try keychainStore.getSecret(for: identifier)
    }

    /// Saves a provider API key exclusively to macOS Keychain.
    public func saveAPIKey(_ rawKey: String, for provider: OraAIProvider) throws {
        guard let identifier = provider.secretKeyIdentifier else { return }
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw KeychainError.emptySecret
        }
        try keychainStore.setSecret(trimmed, for: identifier)
        configuredProviders.insert(provider)
        OraAIBroadcast.postKeychainStatusChanged(center: notificationCenter)
    }

    /// Deletes a provider API key from macOS Keychain.
    public func clearAPIKey(for provider: OraAIProvider) throws {
        guard let identifier = provider.secretKeyIdentifier else { return }
        try keychainStore.deleteSecret(for: identifier)
        configuredProviders.remove(provider)
        OraAIBroadcast.postKeychainStatusChanged(center: notificationCenter)
    }

    // MARK: - Conversation Persistence (Non-Secret)

    public func upsertConversation(_ conversation: OraAIConversation) {
        var clipped = conversation
        if clipped.messages.count > Self.maxMessagesPerConversation {
            clipped.messages = Array(clipped.messages.suffix(Self.maxMessagesPerConversation))
        }
        if let idx = conversations.firstIndex(where: { $0.id == clipped.id }) {
            conversations[idx] = clipped
        } else {
            conversations.insert(clipped, at: 0)
        }
        conversations.sort { $0.updatedAt > $1.updatedAt }
        if conversations.count > Self.maxPersistedConversations {
            conversations = Array(conversations.prefix(Self.maxPersistedConversations))
        }
        persistConversations()
    }

    public func deleteConversation(id: UUID) {
        conversations.removeAll { $0.id == id }
        persistConversations()
    }

    public func clearAllConversations() {
        conversations.removeAll()
        userDefaults?.removeObject(forKey: Keys.conversations)
        OraAIBroadcast.postConversationsCleared(center: notificationCenter)
    }

    public var totalMessageCount: Int {
        conversations.reduce(0) { $0 + $1.messages.count }
    }

    // MARK: - Internal Reload & Validation Helpers

    public func reloadFromBackingStore() {
        settings = Self.loadSettings(from: userDefaults)
        let (cachedModels, updatedAt) = Self.loadCachedFreeModels(from: userDefaults)
        if !cachedModels.isEmpty {
            openRouterFreeModels = cachedModels
            freeModelsLastUpdated = updatedAt
        }
        conversations = Self.loadConversations(from: userDefaults)
        refreshKeychainStatuses()
    }

    public nonisolated static func sanitizeEndpointURL(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil,
              components.password == nil,
              let url = components.url
        else {
            return nil
        }
        var value = url.absoluteString
        while value.hasSuffix("/") {
            value.removeLast()
        }
        return value
    }

    private func persistSettings() {
        guard let defaults = userDefaults else { return }
        defaults.set(settings.selectedProvider.rawValue, forKey: Keys.selectedProvider)
        defaults.set(settings.selectedModelID, forKey: Keys.selectedModelID)
        defaults.set(settings.customModelID, forKey: Keys.customModelID)
        defaults.set(settings.temperature, forKey: Keys.temperature)
        defaults.set(settings.systemPrompt, forKey: Keys.systemPrompt)
        defaults.set(settings.includePageContextByDefault, forKey: Keys.includePageContext)
        defaults.set(settings.respectZeroAIDomains, forKey: Keys.respectZeroAIDomains)
        defaults.set(settings.ollamaEndpoint, forKey: Keys.sharedOllamaEndpoint)
        defaults.set(settings.customOpenAIEndpoint, forKey: Keys.customOpenAIEndpoint)
    }

    private func persistConversations() {
        guard let defaults = userDefaults else { return }
        if let encoded = try? JSONEncoder().encode(conversations) {
            defaults.set(encoded, forKey: Keys.conversations)
        }
    }

    private static func loadSettings(from defaults: UserDefaults?) -> OraAISettingsSnapshot {
        guard let defaults else {
            return OraAISettingsSnapshot()
        }
        let providerRaw = defaults.string(forKey: Keys.selectedProvider)
        let provider = providerRaw.flatMap(OraAIProvider.init(rawValue:)) ?? .openRouter
        let modelID = defaults.string(forKey: Keys.selectedModelID) ?? provider.defaultModelID
        let customModelID = defaults.string(forKey: Keys.customModelID) ?? ""
        let temperature = defaults.object(forKey: Keys.temperature) != nil
            ? defaults.double(forKey: Keys.temperature)
            : OraAISettingsSnapshot.defaultTemperature
        let systemPrompt = defaults.string(forKey: Keys.systemPrompt) ?? OraAISettingsSnapshot.defaultSystemPrompt
        let includePageContext = defaults.object(forKey: Keys.includePageContext) != nil
            ? defaults.bool(forKey: Keys.includePageContext)
            : true
        let respectZeroAI = defaults.object(forKey: Keys.respectZeroAIDomains) != nil
            ? defaults.bool(forKey: Keys.respectZeroAIDomains)
            : true
        let ollamaEndpoint = sanitizeEndpointURL(defaults.string(forKey: Keys.sharedOllamaEndpoint))
            ?? defaultOllamaEndpoint
        let customEndpoint = sanitizeEndpointURL(defaults.string(forKey: Keys.customOpenAIEndpoint))
            ?? OraAIProvider.customOpenAICompatible.defaultBaseURL

        return OraAISettingsSnapshot(
            selectedProvider: provider,
            selectedModelID: modelID,
            customModelID: customModelID,
            temperature: temperature,
            systemPrompt: systemPrompt,
            includePageContextByDefault: includePageContext,
            respectZeroAIDomains: respectZeroAI,
            ollamaEndpoint: ollamaEndpoint,
            customOpenAIEndpoint: customEndpoint
        )
    }

    private static func loadCachedFreeModels(from defaults: UserDefaults?) -> ([OraAIModelOption], Date?) {
        guard let defaults,
              let data = defaults.data(forKey: Keys.cachedOpenRouterFreeModels),
              let decoded = try? JSONDecoder().decode([OraAIModelOption].self, from: data)
        else {
            return ([], nil)
        }
        let ts = defaults.double(forKey: Keys.cachedOpenRouterFreeModelsUpdatedAt)
        let date = ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        return (decoded, date)
    }

    private static func loadConversations(from defaults: UserDefaults?) -> [OraAIConversation] {
        guard let defaults,
              let data = defaults.data(forKey: Keys.conversations),
              let decoded = try? JSONDecoder().decode([OraAIConversation].self, from: data)
        else {
            return []
        }
        return decoded
    }

    private func installObservers() {
        let configObserver = OraAINotificationObserverBox(
            center: notificationCenter,
            name: OraAIBroadcast.didChangeConfigNotification
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                self?.reloadSettingsIfExternal()
            }
        }
        let keychainObserver = OraAINotificationObserverBox(
            center: notificationCenter,
            name: OraAIBroadcast.didChangeKeychainStatusNotification
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                self?.refreshKeychainStatuses()
            }
        }
        let clearObserver = OraAINotificationObserverBox(
            center: notificationCenter,
            name: OraAIBroadcast.didClearConversationsNotification
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.conversations = Self.loadConversations(from: self.userDefaults)
            }
        }
        observerBoxes = [configObserver, keychainObserver, clearObserver]
    }

    private func reloadSettingsIfExternal() {
        // Ephemeral in-memory stores (`userDefaults == nil`, e.g. incognito or isolated test harnesses)
        // have no backing UserDefaults to reload from; reloading `nil` would wipe in-memory mutations.
        guard userDefaults != nil else { return }
        let reloaded = Self.loadSettings(from: userDefaults)
        if reloaded != settings {
            settings = reloaded
        }
        let (cached, updatedAt) = Self.loadCachedFreeModels(from: userDefaults)
        if !cached.isEmpty && cached != openRouterFreeModels {
            openRouterFreeModels = cached
            freeModelsLastUpdated = updatedAt
        }
    }
}
