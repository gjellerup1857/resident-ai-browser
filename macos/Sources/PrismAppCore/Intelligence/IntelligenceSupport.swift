import AppKit
import Foundation
import PrismCoreService
import PrismSecurity
import SwiftUI

// ============================================================================
// Project Prism for macOS — Native AI Intelligence Shared Infrastructure
// ============================================================================
// Common Zero-AI fail-closed security gate, real OraAIClient dispatcher,
// safe JSON literal encoding, and window-safe NSHostingView container shared
// across all BP-05 native intelligence engines.

/// Unified error surface for native AI intelligence engines.
public enum IntelligenceError: Error, Sendable, Equatable, LocalizedError {
    case zeroAiBlocked(url: String)
    case emptyInput(String)
    case unsafeGeneratedCSS(reasons: [String])
    case noReadableTabs
    case noVideoContext
    case providerUnavailable(String)
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .zeroAiBlocked:
            return "目前頁面受 Zero-AI 安全保護，已封鎖所有讀取、改寫與 AI 傳送。"
        case .emptyInput(let detail):
            return detail
        case .unsafeGeneratedCSS(let reasons):
            let summary = reasons.prefix(3).joined(separator: "、")
            return "已攔截不安全的重塑樣式規則（\(summary)）。"
        case .noReadableTabs:
            return "沒有可供分析的安全分頁（Zero-AI 敏感網域已自動跳過）。"
        case .noVideoContext:
            return "目前頁面未偵測到影片字幕或章節資料。"
        case .providerUnavailable(let detail):
            return detail
        case .executionFailed(let detail):
            return detail
        }
    }
}

/// Fail-closed Zero-AI security gate reusing `ZeroAiPolicyEvaluator` (synced with
/// `contracts/security/zero_ai_domains.toml` and Rust `prism-guard` normalization).
@MainActor
public final class IntelligenceSecurityGate {
    private let evaluator: ZeroAiPolicyEvaluator
    private let policyProvider: @MainActor () -> SecurityPolicyConfig

    public init(
        zeroAiConfigPath: String = "",
        policyProvider: @escaping @MainActor () -> SecurityPolicyConfig = { .safeDefault }
    ) {
        self.evaluator = ZeroAiPolicyEvaluator(zeroAiConfigPath: zeroAiConfigPath)
        self.policyProvider = policyProvider
    }

    public convenience init(coreService: PrismCoreService) {
        self.init(
            zeroAiConfigPath: coreService.zeroAiConfigPath,
            policyProvider: { coreService.getSecurityPolicy() }
        )
    }

    /// Evaluates whether `url` is blocked by Zero-AI domain protection under live policy.
    public func isZeroAiBlocked(url: String) -> Bool {
        evaluator.isBlocked(url: url, policy: policyProvider())
    }

    /// Throws `IntelligenceError.zeroAiBlocked` if `url` is blocked, enforcing 0 bytes read.
    public func assertAllowed(url: String) throws {
        if isZeroAiBlocked(url: url) {
            throw IntelligenceError.zeroAiBlocked(url: url)
        }
    }
}

/// Real LLM dispatcher backed exclusively by `OraAIClient` and `OraAIConfigStore` (Keychain-only).
/// Never fabricates mock responses when an API key is missing or a provider request fails.
@MainActor
public final class IntelligenceLLMDispatcher {
    public let client: OraAIClient
    public let configStore: OraAIConfigStore

    public init(
        client: OraAIClient = OraAIClient(),
        configStore: OraAIConfigStore = .shared
    ) {
        self.client = client
        self.configStore = configStore
    }

    /// Whether the currently selected provider can dispatch a real request immediately.
    public var isConfiguredForRealInference: Bool {
        let provider = configStore.settings.selectedProvider
        return configStore.isProviderReady(provider)
    }

    /// Dispatches a non-streaming real completion request via `OraAIClient`.
    public func send(
        messages: [OraAIMessage],
        temperature: Double? = nil,
        maxTokens: Int? = 1536,
        zdrEnforced: Bool = true
    ) async throws -> OraAIChatResponse {
        let settings = configStore.settings
        let provider = settings.selectedProvider
        let modelID = settings.effectiveModelID
        let apiKey = try configStore.loadAPIKey(for: provider)
        let baseURL = configStore.baseURL(for: provider)

        return try await client.sendMessage(
            provider: provider,
            modelID: modelID,
            messages: messages,
            temperature: temperature ?? min(settings.temperature, 0.4),
            maxTokens: maxTokens,
            apiKey: apiKey,
            baseURLOverride: baseURL,
            zdrEnforced: zdrEnforced
        )
    }

    /// Dispatches a real streaming completion request via `OraAIClient`.
    public func stream(
        messages: [OraAIMessage],
        temperature: Double? = nil,
        maxTokens: Int? = 1536,
        zdrEnforced: Bool = true
    ) throws -> AsyncThrowingStream<OraAIStreamDelta, Error> {
        let settings = configStore.settings
        let provider = settings.selectedProvider
        let modelID = settings.effectiveModelID
        let apiKey = try configStore.loadAPIKey(for: provider)
        let baseURL = configStore.baseURL(for: provider)

        return client.streamMessage(
            provider: provider,
            modelID: modelID,
            messages: messages,
            temperature: temperature ?? min(settings.temperature, 0.5),
            maxTokens: maxTokens,
            apiKey: apiKey,
            baseURLOverride: baseURL,
            zdrEnforced: zdrEnforced
        )
    }
}

/// Shared JSON helper producing safe JS-embeddable literals without raw string interpolation.
public enum IntelligenceJSONHelper {
    public static func encodeJSONLiteral(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let raw = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        // Escape line/paragraph separators and closing script tags so literals are always safe inside JS.
        return raw
            .replacingOccurrences(of: "</", with: "<\\/")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    /// Strips optional Markdown fenced code blocks (e.g. ```css ... ``` or ```json ... ```).
    public static func stripCodeFences(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else { return trimmed }
        var lines = trimmed.components(separatedBy: .newlines)
        if !lines.isEmpty, lines.first?.trimmingCharacters(in: .whitespaces).hasPrefix("```") == true {
            lines.removeFirst()
        }
        if !lines.isEmpty, lines.last?.trimmingCharacters(in: .whitespaces) == "```" {
            lines.removeLast()
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Window-safe `NSHostingView` preventing SwiftUI intrinsic content growth from stretching
/// or overflowing the enclosing macOS browser window, side panel, or popover.
@MainActor
public final class IntelligenceSafeHostingView<Content: View>: NSHostingView<Content> {
    public required init(rootView: Content) {
        super.init(rootView: rootView)
        if #available(macOS 13.0, *) {
            self.sizingOptions = []
        }
        wantsLayer = true
        layer?.masksToBounds = true
        setContentHuggingPriority(.init(1), for: .horizontal)
        setContentHuggingPriority(.init(1), for: .vertical)
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        setContentCompressionResistancePriority(.init(1), for: .vertical)
    }

    @available(*, unavailable)
    @MainActor @objc public required dynamic init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }
}
