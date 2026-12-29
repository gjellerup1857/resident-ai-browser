import Foundation

// ============================================================================
// Project Prism for macOS — Multi-AI Tab Relay Data Models
// ============================================================================
// Typed, Swift 6 `Sendable` models for orchestrating automated multi-turn
// conversations across live web AI tabs (Gemini, ChatGPT, DeepSeek, Claude,
// Muse, or custom 3-point recorded web chat tabs) inside Project Prism.

/// Supported web-based AI chat providers for Multi-AI Tab Relay.
public enum WebAiProviderKind: String, CaseIterable, Identifiable, Codable, Sendable, Hashable {
    case geminiWeb = "gemini_web"
    case chatgptWeb = "chatgpt_web"
    case deepseekWeb = "deepseek_web"
    case claudeWeb = "claude_web"
    case museWeb = "muse_web"
    case customRecorded = "custom_recorded"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .geminiWeb:
            return "Gemini 網頁版"
        case .chatgptWeb:
            return "ChatGPT 網頁版"
        case .deepseekWeb:
            return "DeepSeek 網頁版"
        case .claudeWeb:
            return "Claude 網頁版"
        case .museWeb:
            return "Muse 網頁版"
        case .customRecorded:
            return "自訂網頁 AI"
        }
    }

    public var badgeShortName: String {
        switch self {
        case .geminiWeb: return "Gemini"
        case .chatgptWeb: return "ChatGPT"
        case .deepseekWeb: return "DeepSeek"
        case .claudeWeb: return "Claude"
        case .museWeb: return "Muse"
        case .customRecorded: return "Custom"
        }
    }
}

/// Conversation topology across participating web AI tabs.
public enum MultiAiRelayMode: String, CaseIterable, Identifiable, Codable, Sendable, Hashable {
    case pingPong = "ping_pong"
    case roundRobin = "round_robin"
    case moderatorPanel = "moderator_panel"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .pingPong:
            return "雙人對談（Ping-Pong）"
        case .roundRobin:
            return "圓桌接力（Round-Robin）"
        case .moderatorPanel:
            return "主持人彙整（Moderator）"
        }
    }
}

/// Safety and loop-control guardrails enforced by `MultiAiRelayEngine`.
public struct MultiAiRelayGuardrails: Codable, Sendable, Equatable, Hashable {
    public static let hardMaxRounds = 20
    public static let hardMaxTurnTimeoutSeconds = 300
    public static let minDomStabilityWindowMs = 200
    public static let maxDomStabilityWindowMs = 10_000
    public static let hardMaxForwardedChars = 16_000

    public var maxRounds: Int
    public var perTurnTimeoutSeconds: Int
    public var domStabilityWindowMs: Int
    public var maxForwardedChars: Int
    public var requireHumanApprovalPerTurn: Bool
    /// When `true` (default), Relay sends prompts and reads replies directly via each background
    /// tab's isolated CDP channel without switching the user's active tab or stealing window focus.
    public var silentBackgroundMode: Bool

    public init(
        maxRounds: Int = 5,
        perTurnTimeoutSeconds: Int = 90,
        domStabilityWindowMs: Int = 1500,
        maxForwardedChars: Int = 8000,
        requireHumanApprovalPerTurn: Bool = false,
        silentBackgroundMode: Bool = true
    ) {
        self.maxRounds = Self.clampRounds(maxRounds)
        self.perTurnTimeoutSeconds = Self.clampTimeout(perTurnTimeoutSeconds)
        self.domStabilityWindowMs = Self.clampStabilityWindow(domStabilityWindowMs)
        self.maxForwardedChars = Self.clampForwardedChars(maxForwardedChars)
        self.requireHumanApprovalPerTurn = requireHumanApprovalPerTurn
        self.silentBackgroundMode = silentBackgroundMode
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let maxRounds = try container.decodeIfPresent(Int.self, forKey: .maxRounds) ?? 5
        let timeout = try container.decodeIfPresent(Int.self, forKey: .perTurnTimeoutSeconds) ?? 90
        let stability = try container.decodeIfPresent(Int.self, forKey: .domStabilityWindowMs) ?? 1500
        let maxChars = try container.decodeIfPresent(Int.self, forKey: .maxForwardedChars) ?? 8000
        let approval = try container.decodeIfPresent(Bool.self, forKey: .requireHumanApprovalPerTurn) ?? false
        let silent = try container.decodeIfPresent(Bool.self, forKey: .silentBackgroundMode) ?? true
        self.init(
            maxRounds: maxRounds,
            perTurnTimeoutSeconds: timeout,
            domStabilityWindowMs: stability,
            maxForwardedChars: maxChars,
            requireHumanApprovalPerTurn: approval,
            silentBackgroundMode: silent
        )
    }

    public static func clampRounds(_ value: Int) -> Int {
        min(max(value, 1), hardMaxRounds)
    }

    public static func clampTimeout(_ value: Int) -> Int {
        min(max(value, 5), hardMaxTurnTimeoutSeconds)
    }

    public static func clampStabilityWindow(_ value: Int) -> Int {
        min(max(value, minDomStabilityWindowMs), maxDomStabilityWindowMs)
    }

    public static func clampForwardedChars(_ value: Int) -> Int {
        min(max(value, 256), hardMaxForwardedChars)
    }
}

/// A live non-incognito browser tab participating in a Multi-AI Relay session.
public struct MultiAiRelayParticipant: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: UUID
    public let targetID: String
    public var displayName: String
    public var provider: WebAiProviderKind
    public let allowedOrigin: String
    public var rolePrompt: String

    public init(
        id: UUID = UUID(),
        targetID: String,
        displayName: String,
        provider: WebAiProviderKind,
        allowedOrigin: String,
        rolePrompt: String = ""
    ) {
        self.id = id
        self.targetID = targetID
        self.displayName = displayName
        self.provider = provider
        self.allowedOrigin = allowedOrigin
        self.rolePrompt = rolePrompt
    }
}

/// Status of an individual turn recorded in the relay transcript.
public enum MultiAiRelayTurnStatus: String, Codable, Sendable, Equatable {
    case sending
    case waitingStream = "waiting_stream"
    case completed
    case paused
    case rejected
    case failed
}

/// Single turn entry in the unified Multi-AI Relay transcript.
public struct MultiAiRelayTranscriptEntry: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let round: Int
    public let senderTargetID: String
    public let senderDisplayName: String
    public let senderProvider: WebAiProviderKind
    public let receiverTargetID: String?
    public let receiverDisplayName: String?
    public let messageText: String
    public let status: MultiAiRelayTurnStatus
    public let durationMs: Int
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        round: Int,
        senderTargetID: String,
        senderDisplayName: String,
        senderProvider: WebAiProviderKind,
        receiverTargetID: String? = nil,
        receiverDisplayName: String? = nil,
        messageText: String,
        status: MultiAiRelayTurnStatus,
        durationMs: Int = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.round = round
        self.senderTargetID = senderTargetID
        self.senderDisplayName = senderDisplayName
        self.senderProvider = senderProvider
        self.receiverTargetID = receiverTargetID
        self.receiverDisplayName = receiverDisplayName
        self.messageText = messageText
        self.status = status
        self.durationMs = durationMs
        self.createdAt = createdAt
    }
}

/// Live partial-response snapshot streamed into the Side Panel while a background AI tab is generating.
public struct MultiAiRelayStreamingPreview: Sendable, Equatable {
    public let round: Int
    public let senderTargetID: String
    public let senderDisplayName: String
    public let senderProvider: WebAiProviderKind
    public let receiverDisplayName: String?
    public let partialText: String
    public let isStreaming: Bool

    public init(
        round: Int,
        senderTargetID: String,
        senderDisplayName: String,
        senderProvider: WebAiProviderKind,
        receiverDisplayName: String?,
        partialText: String,
        isStreaming: Bool
    ) {
        self.round = round
        self.senderTargetID = senderTargetID
        self.senderDisplayName = senderDisplayName
        self.senderProvider = senderProvider
        self.receiverDisplayName = receiverDisplayName
        self.partialText = partialText
        self.isStreaming = isStreaming
    }
}

/// Pending human approval payload when `requireHumanApprovalPerTurn` is enabled.
public struct MultiAiRelayPendingApproval: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let round: Int
    public let fromParticipant: MultiAiRelayParticipant
    public let toParticipant: MultiAiRelayParticipant
    public let proposedPayload: String

    public init(
        id: UUID = UUID(),
        round: Int,
        fromParticipant: MultiAiRelayParticipant,
        toParticipant: MultiAiRelayParticipant,
        proposedPayload: String
    ) {
        self.id = id
        self.round = round
        self.fromParticipant = fromParticipant
        self.toParticipant = toParticipant
        self.proposedPayload = proposedPayload
    }
}

/// Observable execution state of `MultiAiRelayEngine`.
public enum MultiAiRelayState: Sendable, Equatable {
    case idle
    case validating
    case running(round: Int, activeTargetID: String, phase: String)
    case awaitingHumanApproval(MultiAiRelayPendingApproval)
    case paused(round: Int)
    case completed(totalRounds: Int)
    case stopped
    case failed(String)

    public var isActive: Bool {
        switch self {
        case .validating, .running, .awaitingHumanApproval, .paused:
            return true
        case .idle, .completed, .stopped, .failed:
            return false
        }
    }
}

/// Typed errors raised by `MultiAiRelayEngine` and `WebAiAdapterRegistry`.
public enum MultiAiRelayError: Error, LocalizedError, Sendable, Equatable {
    case insufficientParticipants(minimumRequired: Int)
    case tooManyParticipants(maximumAllowed: Int)
    case emptyInitialPrompt
    case alreadyRunning
    case zeroAiDomainBlocked(targetID: String, url: String)
    case incognitoTabForbidden(targetID: String)
    case targetNotFound(targetID: String)
    case originDriftDetected(targetID: String, expectedOrigin: String, actualOrigin: String)
    case turnTimedOut(targetID: String, timeoutSeconds: Int)
    case emptyResponseExtracted(targetID: String)
    case transportFailure(targetID: String, detail: String)
    case invalidCustomAdapter(String)
    case storageFailure(path: String, detail: String)

    public var errorDescription: String? {
        switch self {
        case .insufficientParticipants(let minReq):
            return "至少需要選擇 \(minReq) 個網頁 AI 分頁才能啟動互聊。"
        case .tooManyParticipants(let maxAllowed):
            return "單次互聊最多僅支援 \(maxAllowed) 個參與分頁。"
        case .emptyInitialPrompt:
            return "請輸入初始討論主題或提問內容。"
        case .alreadyRunning:
            return "目前已有進行中的多 AI 互聊工作階段，請先停止後再啟動。"
        case .zeroAiDomainBlocked(let targetID, let url):
            return "基於 Zero-AI 敏感網域保護，禁止分頁「\(targetID)」（\(url)）參與跨分頁互聊。"
        case .incognitoTabForbidden(let targetID):
            return "無痕分頁「\(targetID)」禁止參與跨分頁 AI 互聊。"
        case .targetNotFound(let targetID):
            return "找不到指定分頁「\(targetID)」（可能已關閉）。"
        case .originDriftDetected(let targetID, let expected, let actual):
            return "偵測到分頁「\(targetID)」中途導向至非原來源（預期 \(expected)，實際 \(actual)），已基於安全策略立即中止。"
        case .turnTimedOut(let targetID, let seconds):
            return "等待分頁「\(targetID)」回覆逾時（超過 \(seconds) 秒）。"
        case .emptyResponseExtracted(let targetID):
            return "無法從分頁「\(targetID)」萃取到有效的新回覆內容。"
        case .transportFailure(let targetID, let detail):
            return "操作分頁「\(targetID)」失敗：\(detail)"
        case .invalidCustomAdapter(let detail):
            return "自訂網頁 AI 適配器無效：\(detail)"
        case .storageFailure(let path, let detail):
            return "讀寫自訂適配器檔案失敗（\(path)）：\(detail)"
        }
    }
}
