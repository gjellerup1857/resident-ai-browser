import Foundation
import PrismSecurity

// ============================================================================
// Project Prism for macOS — Ora AI Real Multi-Provider HTTP / SSE Client
// ============================================================================
// 100% real network flow backed by Foundation `URLSession` (zero mock responses).
// Supports:
// - OpenRouter (`POST /api/v1/chat/completions`, `GET /api/v1/models` `:free` discovery)
// - OpenAI / DeepSeek / Groq / Custom OpenAI-compatible (`/chat/completions` + SSE)
// - Anthropic (`POST /v1/messages` with `x-api-key` + `anthropic-version: 2023-06-01` + SSE)
// - Google Gemini (`POST /v1beta/models/<model>:generateContent` & `:streamGenerateContent?alt=sse`)
// - Local Ollama (`POST /api/chat` NDJSON streaming + JSON)

/// Structured errors surfaced by `OraAIClient` (never includes raw API keys).
public enum OraAIClientError: Error, Sendable, Equatable, LocalizedError {
    case missingAPIKey(provider: OraAIProvider)
    case invalidEndpointURL(String)
    case emptyModelID
    case emptyMessages
    case httpError(statusCode: Int, message: String)
    case invalidResponse(String)
    case networkFailure(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey(let provider):
            return "尚未設定 \(provider.displayName) 的 API 金鑰。請前往「設定 → Ora AI」或「AI 引擎與金鑰」安全存入 macOS Keychain。"
        case .invalidEndpointURL(let raw):
            return "無效的 API 端點網址：\(raw)"
        case .emptyModelID:
            return "請先選擇或輸入有效的模型 ID。"
        case .emptyMessages:
            return "對話訊息不可為空。"
        case .httpError(let statusCode, let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "AI 服務回傳 HTTP \(statusCode) 錯誤。"
            }
            return "AI 服務回傳 HTTP \(statusCode)：\(trimmed)"
        case .invalidResponse(let detail):
            return "無法解析 AI 服務回應：\(detail)"
        case .networkFailure(let detail):
            return "無法連線至 AI 服務：\(detail)"
        case .cancelled:
            return "已停止生成。"
        }
    }
}

/// Complete non-streaming response returned by `OraAIClient`.
public struct OraAIChatResponse: Equatable, Sendable {
    public let content: String
    public let modelID: String
    public let provider: OraAIProvider

    public init(content: String, modelID: String, provider: OraAIProvider) {
        self.content = content
        self.modelID = modelID
        self.provider = provider
    }
}

/// Incremental text delta emitted while streaming from a provider.
public struct OraAIStreamDelta: Equatable, Sendable {
    public let text: String
    public let modelID: String?
    public let isDone: Bool

    public init(text: String, modelID: String? = nil, isDone: Bool = false) {
        self.text = text
        self.modelID = modelID
        self.isDone = isDone
    }
}

/// Low-level HTTP response container for `OraAIHTTPTransport`.
public struct OraAIHTTPResponse: Sendable {
    public let statusCode: Int
    public let contentType: String?
    public let headers: [String: String]
    public let body: Data

    public init(
        statusCode: Int,
        contentType: String? = nil,
        headers: [String: String] = [:],
        body: Data
    ) {
        self.statusCode = statusCode
        self.contentType = contentType
        self.headers = headers
        self.body = body
    }
}

/// Tool schema exposed to LLM providers during multi-round MCP tool-calling.
public struct OraAIToolDefinition: Equatable, Hashable, Sendable {
    public let name: String
    public let description: String
    public let parametersSchema: OraMcpJSONValue

    public init(
        name: String,
        description: String,
        parametersSchema: OraMcpJSONValue = .emptyObjectSchema
    ) {
        self.name = name
        self.description = description
        self.parametersSchema = parametersSchema
    }

    public init(descriptor: OraMcpToolDescriptor) {
        let prefix = "[\(descriptor.serverName)] "
        let desc = descriptor.description.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = descriptor.qualifiedFunctionName
        self.description = desc.isEmpty ? "\(prefix)\(descriptor.name)" : "\(prefix)\(desc)"
        self.parametersSchema = descriptor.inputSchema
    }
}

/// A single tool call requested by an LLM response.
public struct OraAIToolCallRequest: Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let argumentsJSON: String

    public init(id: String, name: String, argumentsJSON: String) {
        self.id = id
        self.name = name
        self.argumentsJSON = argumentsJSON
    }
}

/// Normalized turn emitted by a single non-streaming tool-capable LLM call.
public struct OraAIChatTurnResult: Equatable, Sendable {
    public let content: String
    public let toolCalls: [OraAIToolCallRequest]
    public let modelID: String
    public let provider: OraAIProvider

    public init(
        content: String,
        toolCalls: [OraAIToolCallRequest],
        modelID: String,
        provider: OraAIProvider
    ) {
        self.content = content
        self.toolCalls = toolCalls
        self.modelID = modelID
        self.provider = provider
    }
}

/// Wire-level multi-turn transcript entry supporting tool calls and tool outputs across providers.
public enum OraAIConversationWireTurn: Equatable, Sendable {
    case system(String)
    case user(String)
    case assistant(text: String, toolCalls: [OraAIToolCallRequest])
    case toolResult(callID: String, toolName: String, content: String, isError: Bool)
}

/// Outcome returned by the caller's tool executor closure in `runToolCallingLoop`.
public struct OraAIToolExecutionOutcome: Equatable, Sendable {
    public let content: String
    public let isError: Bool

    public init(content: String, isError: Bool = false) {
        self.content = content
        self.isError = isError
    }
}

/// Streaming event produced by `OraAIHTTPTransport.stream`.
public enum OraAIHTTPStreamEvent: Sendable {
    case responseMeta(statusCode: Int, contentType: String?)
    case line(String)
    case fullBody(Data)
}

/// Injectable HTTP transport abstraction. Production code uses `URLSessionOraAIHTTPTransport`.
public protocol OraAIHTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> OraAIHTTPResponse
    func stream(for request: URLRequest) -> AsyncThrowingStream<OraAIHTTPStreamEvent, Error>
}

/// Production `URLSession` transport implementing real HTTPS requests and SSE / NDJSON streaming.
public final class URLSessionOraAIHTTPTransport: OraAIHTTPTransport, Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func data(for request: URLRequest) async throws -> OraAIHTTPResponse {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw OraAIClientError.invalidResponse("非 HTTP 回應")
            }
            let contentType = http.value(forHTTPHeaderField: "Content-Type")
            var normalizedHeaders: [String: String] = [:]
            for (rawKey, rawValue) in http.allHeaderFields {
                let key = String(describing: rawKey).lowercased()
                let value = String(describing: rawValue)
                normalizedHeaders[key] = value
            }
            return OraAIHTTPResponse(
                statusCode: http.statusCode,
                contentType: contentType,
                headers: normalizedHeaders,
                body: data
            )
        } catch is CancellationError {
            throw OraAIClientError.cancelled
        } catch let error as OraAIClientError {
            throw error
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw OraAIClientError.cancelled
        } catch {
            throw OraAIClientError.networkFailure(error.localizedDescription)
        }
    }

    public func stream(for request: URLRequest) -> AsyncThrowingStream<OraAIHTTPStreamEvent, Error> {
        let session = self.session
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        continuation.finish(throwing: OraAIClientError.invalidResponse("非 HTTP 串流回應"))
                        return
                    }
                    let contentType = http.value(forHTTPHeaderField: "Content-Type")
                    continuation.yield(.responseMeta(statusCode: http.statusCode, contentType: contentType))

                    let loweredType = contentType?.lowercased() ?? ""
                    let isStreamingPayload =
                        loweredType.contains("text/event-stream")
                        || loweredType.contains("application/x-ndjson")
                        || loweredType.contains("application/ndjson")

                    // Non-2xx responses or plain JSON fallback responses are collected in full.
                    if !(200...299).contains(http.statusCode) || (!isStreamingPayload && loweredType.contains("application/json")) {
                        var collected = Data()
                        collected.reserveCapacity(4096)
                        for try await byte in bytes {
                            try Task.checkCancellation()
                            collected.append(byte)
                        }
                        continuation.yield(.fullBody(collected))
                        continuation.finish()
                        return
                    }

                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        continuation.yield(.line(line))
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: OraAIClientError.cancelled)
                } catch let urlError as URLError where urlError.code == .cancelled {
                    continuation.finish(throwing: OraAIClientError.cancelled)
                } catch {
                    continuation.finish(throwing: OraAIClientError.networkFailure(error.localizedDescription))
                }
            }

            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }
}

/// Real multi-provider LLM client for Ora AI.
public final class OraAIClient: Sendable {
    public static let openRouterModelsURLString = "https://openrouter.ai/api/v1/models"
    public static let openRouterReferer = "https://projectprism.app"
    public static let openRouterTitle = "Prism Ora AI"
    public static let anthropicVersion = "2023-06-01"
    public static let defaultAnthropicMaxTokens = 2048
    public static let defaultRequestTimeout: TimeInterval = 60

    private let transport: any OraAIHTTPTransport

    public init(transport: any OraAIHTTPTransport = URLSessionOraAIHTTPTransport()) {
        self.transport = transport
    }

    // MARK: - OpenRouter `:free` Live Model Discovery

    /// Fetches all free models (`:free` suffix or zero prompt+completion pricing) from
    /// `https://openrouter.ai/api/v1/models`. Never fabricates responses on failure.
    public func fetchOpenRouterFreeModels(
        apiKey: RedactedSecretValue? = nil
    ) async throws -> [OraAIModelOption] {
        guard let url = URL(string: Self.openRouterModelsURLString) else {
            throw OraAIClientError.invalidEndpointURL(Self.openRouterModelsURLString)
        }

        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(Self.openRouterReferer, forHTTPHeaderField: "HTTP-Referer")
        request.setValue(Self.openRouterTitle, forHTTPHeaderField: "X-Title")
        if let apiKey, !apiKey.isEmpty {
            let exposed = apiKey.exposeUTF8String().trimmingCharacters(in: .whitespacesAndNewlines)
            if !exposed.isEmpty {
                request.setValue("Bearer \(exposed)", forHTTPHeaderField: "Authorization")
            }
        }

        let response = try await transport.data(for: request)
        guard (200...299).contains(response.statusCode) else {
            throw OraAIClientError.httpError(
                statusCode: response.statusCode,
                message: Self.extractErrorMessage(from: response.body)
            )
        }
        return try Self.parseOpenRouterFreeModels(from: response.body)
    }

    /// Parses and filters OpenRouter `/api/v1/models` JSON payload, retaining only `:free`
    /// or zero-priced (`pricing.prompt == 0 && pricing.completion == 0`) models.
    public static func parseOpenRouterFreeModels(from data: Data) throws -> [OraAIModelOption] {
        let decoded: OpenRouterModelsEnvelope
        do {
            decoded = try JSONDecoder().decode(OpenRouterModelsEnvelope.self, from: data)
        } catch {
            throw OraAIClientError.invalidResponse("OpenRouter 模型清單 JSON 格式錯誤：\(error.localizedDescription)")
        }

        var seen = Set<String>()
        var freeModels: [OraAIModelOption] = []
        freeModels.reserveCapacity(decoded.data.count)

        for entry in decoded.data {
            let trimmedID = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty, !seen.contains(trimmedID) else { continue }

            let isSuffixFree = trimmedID.lowercased().hasSuffix(":free")
            let isZeroPriced = Self.isZeroPrice(entry.pricing?.prompt) && Self.isZeroPrice(entry.pricing?.completion)
            guard isSuffixFree || isZeroPriced else { continue }

            seen.insert(trimmedID)
            let rawName = entry.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let displayName = rawName.isEmpty ? trimmedID : rawName
            freeModels.append(
                OraAIModelOption(
                    id: trimmedID,
                    displayName: displayName,
                    provider: .openRouter,
                    isFree: true,
                    contextLength: entry.contextLength,
                    modelDescription: entry.description
                )
            )
        }

        // Prioritize curated built-in favorites first, then sort remaining models alphabetically.
        let priorityIndex: [String: Int] = Dictionary(
            uniqueKeysWithValues: OraAIModelCatalog.builtInOpenRouterFreeModels.enumerated().map { ($1.id, $0) }
        )

        freeModels.sort { lhs, rhs in
            let lp = priorityIndex[lhs.id] ?? Int.max
            let rp = priorityIndex[rhs.id] ?? Int.max
            if lp != rp {
                return lp < rp
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }

        return freeModels
    }

    // MARK: - Request Construction (All Supported Providers)

    /// Builds a provider-specific `URLRequest` with proper auth headers and wire JSON body.
    public func buildChatRequest(
        provider: OraAIProvider,
        modelID rawModelID: String,
        messages: [OraAIMessage],
        temperature: Double? = nil,
        maxTokens: Int? = nil,
        stream: Bool = true,
        apiKey: RedactedSecretValue? = nil,
        baseURLOverride: String? = nil,
        zdrEnforced: Bool = false
    ) throws -> URLRequest {
        let modelID = rawModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelID.isEmpty else {
            throw OraAIClientError.emptyModelID
        }
        guard !messages.isEmpty else {
            throw OraAIClientError.emptyMessages
        }

        let trimmedKey: String? = {
            guard let apiKey, !apiKey.isEmpty else { return nil }
            let raw = apiKey.exposeUTF8String().trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? nil : raw
        }()

        if provider.requiresAPIKey && trimmedKey == nil {
            throw OraAIClientError.missingAPIKey(provider: provider)
        }

        let resolvedBase = OraAIConfigStore.sanitizeEndpointURL(baseURLOverride) ?? provider.defaultBaseURL

        switch provider {
        case .openRouter, .openAI, .deepSeek, .groq, .customOpenAICompatible:
            return try buildOpenAICompatibleRequest(
                provider: provider,
                baseURL: resolvedBase,
                modelID: modelID,
                messages: messages,
                temperature: temperature,
                maxTokens: maxTokens,
                stream: stream,
                apiKey: trimmedKey,
                zdrEnforced: zdrEnforced
            )

        case .anthropic:
            return try buildAnthropicRequest(
                baseURL: resolvedBase,
                modelID: modelID,
                messages: messages,
                temperature: temperature,
                maxTokens: maxTokens,
                stream: stream,
                apiKey: trimmedKey
            )

        case .gemini:
            return try buildGeminiRequest(
                baseURL: resolvedBase,
                modelID: modelID,
                messages: messages,
                temperature: temperature,
                maxTokens: maxTokens,
                stream: stream,
                apiKey: trimmedKey
            )

        case .ollama:
            return try buildOllamaRequest(
                baseURL: resolvedBase,
                modelID: modelID,
                messages: messages,
                temperature: temperature,
                maxTokens: maxTokens,
                stream: stream,
                apiKey: trimmedKey
            )
        }
    }

    // MARK: - Non-Streaming Chat Dispatch

    /// Sends a single chat request and waits for the full normalized response.
    public func sendMessage(
        provider: OraAIProvider,
        modelID: String,
        messages: [OraAIMessage],
        temperature: Double? = nil,
        maxTokens: Int? = nil,
        apiKey: RedactedSecretValue? = nil,
        baseURLOverride: String? = nil,
        zdrEnforced: Bool = false
    ) async throws -> OraAIChatResponse {
        let request = try buildChatRequest(
            provider: provider,
            modelID: modelID,
            messages: messages,
            temperature: temperature,
            maxTokens: maxTokens,
            stream: false,
            apiKey: apiKey,
            baseURLOverride: baseURLOverride,
            zdrEnforced: zdrEnforced
        )
        let response = try await transport.data(for: request)
        guard (200...299).contains(response.statusCode) else {
            throw OraAIClientError.httpError(
                statusCode: response.statusCode,
                message: Self.extractErrorMessage(from: response.body)
            )
        }
        return try Self.parseNonStreamingResponse(
            provider: provider,
            data: response.body,
            fallbackModelID: modelID
        )
    }

    // MARK: - Streaming Chat Dispatch (SSE / NDJSON with Graceful JSON Fallback)

    /// Streams assistant output chunks incrementally; supports immediate `Task` cancellation.
    public func streamMessage(
        provider: OraAIProvider,
        modelID: String,
        messages: [OraAIMessage],
        temperature: Double? = nil,
        maxTokens: Int? = nil,
        apiKey: RedactedSecretValue? = nil,
        baseURLOverride: String? = nil,
        zdrEnforced: Bool = false
    ) -> AsyncThrowingStream<OraAIStreamDelta, Error> {
        let preparedRequest: URLRequest
        do {
            preparedRequest = try buildChatRequest(
                provider: provider,
                modelID: modelID,
                messages: messages,
                temperature: temperature,
                maxTokens: maxTokens,
                stream: true,
                apiKey: apiKey,
                baseURLOverride: baseURLOverride,
                zdrEnforced: zdrEnforced
            )
        } catch {
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: error)
            }
        }

        let transport = self.transport
        return AsyncThrowingStream { continuation in
            let task = Task {
                var statusCode = 200
                var emittedAnyDelta = false
                var rawFallbackLines: [String] = []

                do {
                    for try await event in transport.stream(for: preparedRequest) {
                        try Task.checkCancellation()
                        switch event {
                        case .responseMeta(let code, _):
                            statusCode = code

                        case .fullBody(let data):
                            guard (200...299).contains(statusCode) else {
                                throw OraAIClientError.httpError(
                                    statusCode: statusCode,
                                    message: Self.extractErrorMessage(from: data)
                                )
                            }
                            let parsed = try Self.parseNonStreamingResponse(
                                provider: provider,
                                data: data,
                                fallbackModelID: modelID
                            )
                            emittedAnyDelta = true
                            continuation.yield(
                                OraAIStreamDelta(text: parsed.content, modelID: parsed.modelID, isDone: true)
                            )

                        case .line(let line):
                            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { continue }
                            if let delta = Self.parseStreamLine(provider: provider, line: trimmed) {
                                if !delta.text.isEmpty {
                                    emittedAnyDelta = true
                                }
                                continuation.yield(delta)
                                if delta.isDone {
                                    continuation.finish()
                                    return
                                }
                            } else if !trimmed.hasPrefix(":") && !trimmed.hasPrefix("event:") {
                                rawFallbackLines.append(trimmed)
                            }
                        }
                    }

                    // If provider returned a plain JSON response without SSE prefix, parse it cleanly.
                    if !emittedAnyDelta && !rawFallbackLines.isEmpty {
                        let joined = rawFallbackLines.joined(separator: "\n")
                        if let fallbackData = joined.data(using: .utf8),
                           let parsed = try? Self.parseNonStreamingResponse(
                               provider: provider,
                               data: fallbackData,
                               fallbackModelID: modelID
                           ) {
                            continuation.yield(
                                OraAIStreamDelta(text: parsed.content, modelID: parsed.modelID, isDone: true)
                            )
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: OraAIClientError.cancelled)
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }

    // MARK: - Response Parsing (Non-Streaming & Streaming)

    public static func parseNonStreamingResponse(
        provider: OraAIProvider,
        data: Data,
        fallbackModelID: String
    ) throws -> OraAIChatResponse {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OraAIClientError.invalidResponse("回應並非有效的 JSON 物件")
        }

        switch provider {
        case .openRouter, .openAI, .deepSeek, .groq, .customOpenAICompatible:
            guard let choices = root["choices"] as? [[String: Any]],
                  let first = choices.first,
                  let message = first["message"] as? [String: Any]
            else {
                throw OraAIClientError.invalidResponse("缺少 choices[0].message")
            }
            let content: String
            if let text = message["content"] as? String {
                content = text
            } else if let parts = message["content"] as? [[String: Any]] {
                content = parts.compactMap { $0["text"] as? String }.joined()
            } else {
                throw OraAIClientError.invalidResponse("缺少 message.content")
            }
            let model = (root["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackModelID
            return OraAIChatResponse(content: content, modelID: model, provider: provider)

        case .anthropic:
            guard let blocks = root["content"] as? [[String: Any]] else {
                throw OraAIClientError.invalidResponse("缺少 Anthropic content 陣列")
            }
            let text = blocks
                .filter { ($0["type"] as? String) == "text" }
                .compactMap { $0["text"] as? String }
                .joined()
            let model = (root["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackModelID
            return OraAIChatResponse(content: text, modelID: model, provider: provider)

        case .gemini:
            guard let candidates = root["candidates"] as? [[String: Any]],
                  let first = candidates.first,
                  let contentObj = first["content"] as? [String: Any],
                  let parts = contentObj["parts"] as? [[String: Any]]
            else {
                throw OraAIClientError.invalidResponse("缺少 Gemini candidates[0].content.parts")
            }
            let text = parts.compactMap { $0["text"] as? String }.joined()
            let model = (root["modelVersion"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackModelID
            return OraAIChatResponse(content: text, modelID: model, provider: provider)

        case .ollama:
            guard let message = root["message"] as? [String: Any],
                  let text = message["content"] as? String
            else {
                throw OraAIClientError.invalidResponse("缺少 Ollama message.content")
            }
            let model = (root["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackModelID
            return OraAIChatResponse(content: text, modelID: model, provider: provider)
        }
    }

    public static func parseStreamLine(provider: OraAIProvider, line: String) -> OraAIStreamDelta? {
        switch provider {
        case .openRouter, .openAI, .deepSeek, .groq, .customOpenAICompatible:
            guard line.hasPrefix("data:") else { return nil }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
            if payload == "[DONE]" {
                return OraAIStreamDelta(text: "", modelID: nil, isDone: true)
            }
            guard let data = payload.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = root["choices"] as? [[String: Any]],
                  let first = choices.first
            else {
                return nil
            }
            let model = root["model"] as? String
            if let delta = first["delta"] as? [String: Any] {
                if let text = delta["content"] as? String {
                    return OraAIStreamDelta(text: text, modelID: model, isDone: false)
                }
            }
            if let finishReason = first["finish_reason"] as? String, !finishReason.isEmpty {
                return OraAIStreamDelta(text: "", modelID: model, isDone: false)
            }
            return nil

        case .anthropic:
            guard line.hasPrefix("data:") else { return nil }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let data = payload.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let eventType = root["type"] as? String
            else {
                return nil
            }
            switch eventType {
            case "content_block_delta":
                if let delta = root["delta"] as? [String: Any],
                   let text = delta["text"] as? String {
                    return OraAIStreamDelta(text: text, modelID: nil, isDone: false)
                }
                return nil
            case "message_start":
                let message = root["message"] as? [String: Any]
                let model = message?["model"] as? String
                return OraAIStreamDelta(text: "", modelID: model, isDone: false)
            case "message_stop":
                return OraAIStreamDelta(text: "", modelID: nil, isDone: true)
            default:
                return nil
            }

        case .gemini:
            let payload: String
            if line.hasPrefix("data:") {
                payload = line.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                payload = line
            }
            guard let data = payload.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let candidates = root["candidates"] as? [[String: Any]],
                  let first = candidates.first,
                  let contentObj = first["content"] as? [String: Any],
                  let parts = contentObj["parts"] as? [[String: Any]]
            else {
                return nil
            }
            let text = parts.compactMap { $0["text"] as? String }.joined()
            let model = root["modelVersion"] as? String
            return OraAIStreamDelta(text: text, modelID: model, isDone: false)

        case .ollama:
            guard let data = line.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                return nil
            }
            let model = root["model"] as? String
            let done = (root["done"] as? Bool) ?? false
            let message = root["message"] as? [String: Any]
            let text = (message?["content"] as? String) ?? ""
            return OraAIStreamDelta(text: text, modelID: model, isDone: done)
        }
    }

    // MARK: - Private Provider Builders

    private func buildOpenAICompatibleRequest(
        provider: OraAIProvider,
        baseURL: String,
        modelID: String,
        messages: [OraAIMessage],
        temperature: Double?,
        maxTokens: Int?,
        stream: Bool,
        apiKey: String?,
        zdrEnforced: Bool
    ) throws -> URLRequest {
        let endpointString: String
        if baseURL.lowercased().hasSuffix("/chat/completions") {
            endpointString = baseURL
        } else {
            endpointString = "\(baseURL)/chat/completions"
        }

        guard let url = URL(string: endpointString) else {
            throw OraAIClientError.invalidEndpointURL(endpointString)
        }

        var request = URLRequest(url: url, timeoutInterval: Self.defaultRequestTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if stream {
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        }
        if let apiKey {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        if provider == .openRouter {
            request.setValue(Self.openRouterReferer, forHTTPHeaderField: "HTTP-Referer")
            request.setValue(Self.openRouterTitle, forHTTPHeaderField: "X-Title")
        }

        let wireMessages: [[String: String]] = messages.map { msg in
            [
                "role": msg.role.rawValue,
                "content": msg.content,
            ]
        }

        var body: [String: Any] = [
            "model": modelID,
            "messages": wireMessages,
            "stream": stream,
        ]
        if let temperature {
            body["temperature"] = temperature
        }
        if let maxTokens {
            body["max_tokens"] = maxTokens
        }
        if provider == .openRouter && zdrEnforced {
            body["provider"] = [
                "data_collection": "deny",
                "zdr": true,
            ]
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func buildAnthropicRequest(
        baseURL: String,
        modelID: String,
        messages: [OraAIMessage],
        temperature: Double?,
        maxTokens: Int?,
        stream: Bool,
        apiKey: String?
    ) throws -> URLRequest {
        let endpointString = baseURL.lowercased().hasSuffix("/messages")
            ? baseURL
            : "\(baseURL)/messages"

        guard let url = URL(string: endpointString) else {
            throw OraAIClientError.invalidEndpointURL(endpointString)
        }

        var request = URLRequest(url: url, timeoutInterval: Self.defaultRequestTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.anthropicVersion, forHTTPHeaderField: "anthropic-version")
        if let apiKey {
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        }

        var systemParts: [String] = []
        var wireMessages: [[String: String]] = []
        for msg in messages {
            switch msg.role {
            case .system:
                let trimmed = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    systemParts.append(trimmed)
                }
            case .user, .assistant:
                wireMessages.append([
                    "role": msg.role.rawValue,
                    "content": msg.content,
                ])
            }
        }

        var body: [String: Any] = [
            "model": modelID,
            "max_tokens": maxTokens ?? Self.defaultAnthropicMaxTokens,
            "messages": wireMessages,
            "stream": stream,
        ]
        if !systemParts.isEmpty {
            body["system"] = systemParts.joined(separator: "\n\n")
        }
        if let temperature {
            body["temperature"] = temperature
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func buildGeminiRequest(
        baseURL: String,
        modelID: String,
        messages: [OraAIMessage],
        temperature: Double?,
        maxTokens: Int?,
        stream: Bool,
        apiKey: String?
    ) throws -> URLRequest {
        let normalizedModel: String
        if modelID.hasPrefix("models/") {
            normalizedModel = String(modelID.dropFirst("models/".count))
        } else {
            normalizedModel = modelID
        }
        guard let encodedModel = normalizedModel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              !encodedModel.isEmpty
        else {
            throw OraAIClientError.emptyModelID
        }

        let suffix = stream ? ":streamGenerateContent?alt=sse" : ":generateContent"
        let endpointString = "\(baseURL)/models/\(encodedModel)\(suffix)"
        guard let url = URL(string: endpointString) else {
            throw OraAIClientError.invalidEndpointURL(endpointString)
        }

        var request = URLRequest(url: url, timeoutInterval: Self.defaultRequestTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey {
            // Pass Gemini API key via official header rather than URL query string to avoid URL leakage.
            request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        }

        var systemParts: [String] = []
        var contents: [[String: Any]] = []
        for msg in messages {
            switch msg.role {
            case .system:
                let trimmed = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    systemParts.append(trimmed)
                }
            case .user:
                contents.append([
                    "role": "user",
                    "parts": [["text": msg.content]],
                ])
            case .assistant:
                contents.append([
                    "role": "model",
                    "parts": [["text": msg.content]],
                ])
            }
        }

        var body: [String: Any] = [
            "contents": contents,
        ]
        if !systemParts.isEmpty {
            body["systemInstruction"] = [
                "parts": [["text": systemParts.joined(separator: "\n\n")]],
            ]
        }

        var generationConfig: [String: Any] = [:]
        if let temperature {
            generationConfig["temperature"] = temperature
        }
        if let maxTokens {
            generationConfig["maxOutputTokens"] = maxTokens
        }
        if !generationConfig.isEmpty {
            body["generationConfig"] = generationConfig
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func buildOllamaRequest(
        baseURL: String,
        modelID: String,
        messages: [OraAIMessage],
        temperature: Double?,
        maxTokens: Int?,
        stream: Bool,
        apiKey: String?
    ) throws -> URLRequest {
        let endpointString = baseURL.lowercased().hasSuffix("/api/chat")
            ? baseURL
            : "\(baseURL)/api/chat"

        guard let url = URL(string: endpointString) else {
            throw OraAIClientError.invalidEndpointURL(endpointString)
        }

        var request = URLRequest(url: url, timeoutInterval: Self.defaultRequestTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let wireMessages: [[String: String]] = messages.map { msg in
            [
                "role": msg.role.rawValue,
                "content": msg.content,
            ]
        }

        var body: [String: Any] = [
            "model": modelID,
            "messages": wireMessages,
            "stream": stream,
        ]
        var options: [String: Any] = [:]
        if let temperature {
            options["temperature"] = temperature
        }
        if let maxTokens {
            options["num_predict"] = maxTokens
        }
        if !options.isEmpty {
            body["options"] = options
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    // MARK: - Helpers

    private static func isZeroPrice(_ value: FlexiblePriceString?) -> Bool {
        guard let raw = value?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Double(raw),
              parsed.isFinite
        else {
            return false
        }
        return parsed == 0.0
    }

    private static func extractErrorMessage(from data: Data) -> String {
        if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let errorObj = root["error"] as? [String: Any],
               let msg = errorObj["message"] as? String, !msg.isEmpty {
                return msg
            }
            if let msg = root["error"] as? String, !msg.isEmpty {
                return msg
            }
            if let msg = root["message"] as? String, !msg.isEmpty {
                return msg
            }
        }
        let plain = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(plain.prefix(240))
    }

    // MARK: - Multi-Round MCP Tool-Calling (OpenRouter / OpenAI / Anthropic / Gemini / Ollama)

    /// Hard ceiling on tool-calling rounds per user prompt to guarantee bounded execution.
    public static let maxToolCallingRounds = 8
    private static let maxToolResultCharacters = 24_000

    /// Builds a provider-specific `URLRequest` including function/tool schemas and multi-turn tool history.
    public func buildChatRequestWithTools(
        provider: OraAIProvider,
        modelID rawModelID: String,
        turns: [OraAIConversationWireTurn],
        tools: [OraAIToolDefinition],
        temperature: Double? = nil,
        maxTokens: Int? = nil,
        apiKey: RedactedSecretValue? = nil,
        baseURLOverride: String? = nil,
        zdrEnforced: Bool = false
    ) throws -> URLRequest {
        let modelID = rawModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelID.isEmpty else {
            throw OraAIClientError.emptyModelID
        }
        guard !turns.isEmpty else {
            throw OraAIClientError.emptyMessages
        }

        let trimmedKey: String? = {
            guard let apiKey, !apiKey.isEmpty else { return nil }
            let raw = apiKey.exposeUTF8String().trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? nil : raw
        }()
        if provider.requiresAPIKey && trimmedKey == nil {
            throw OraAIClientError.missingAPIKey(provider: provider)
        }

        let resolvedBase = OraAIConfigStore.sanitizeEndpointURL(baseURLOverride) ?? provider.defaultBaseURL

        switch provider {
        case .openRouter, .openAI, .deepSeek, .groq, .customOpenAICompatible:
            return try buildOpenAICompatibleToolRequest(
                provider: provider,
                baseURL: resolvedBase,
                modelID: modelID,
                turns: turns,
                tools: tools,
                temperature: temperature,
                maxTokens: maxTokens,
                apiKey: trimmedKey,
                zdrEnforced: zdrEnforced
            )

        case .anthropic:
            return try buildAnthropicToolRequest(
                baseURL: resolvedBase,
                modelID: modelID,
                turns: turns,
                tools: tools,
                temperature: temperature,
                maxTokens: maxTokens,
                apiKey: trimmedKey
            )

        case .gemini:
            return try buildGeminiToolRequest(
                baseURL: resolvedBase,
                modelID: modelID,
                turns: turns,
                tools: tools,
                temperature: temperature,
                maxTokens: maxTokens,
                apiKey: trimmedKey
            )

        case .ollama:
            return try buildOllamaToolRequest(
                baseURL: resolvedBase,
                modelID: modelID,
                turns: turns,
                tools: tools,
                temperature: temperature,
                maxTokens: maxTokens,
                apiKey: trimmedKey
            )
        }
    }

    /// Parses a provider JSON turn response that may contain assistant text, tool calls, or both.
    public static func parseToolCallTurnResponse(
        provider: OraAIProvider,
        data: Data,
        fallbackModelID: String
    ) throws -> OraAIChatTurnResult {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OraAIClientError.invalidResponse("回應並非有效的 JSON 物件")
        }

        switch provider {
        case .openRouter, .openAI, .deepSeek, .groq, .customOpenAICompatible:
            guard let choices = root["choices"] as? [[String: Any]],
                  let first = choices.first,
                  let message = first["message"] as? [String: Any]
            else {
                throw OraAIClientError.invalidResponse("缺少 choices[0].message")
            }

            let content: String
            if let text = message["content"] as? String {
                content = text
            } else if let parts = message["content"] as? [[String: Any]] {
                content = parts.compactMap { $0["text"] as? String }.joined()
            } else {
                content = ""
            }

            var calls: [OraAIToolCallRequest] = []
            if let rawCalls = message["tool_calls"] as? [[String: Any]] {
                for (index, item) in rawCalls.enumerated() {
                    let callID = (item["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                        ?? "call_\(index)_\(UUID().uuidString.prefix(8))"
                    guard let fn = item["function"] as? [String: Any],
                          let name = fn["name"] as? String,
                          !name.isEmpty
                    else {
                        continue
                    }
                    let argsJSON: String
                    if let argStr = fn["arguments"] as? String {
                        argsJSON = argStr
                    } else if let argObj = fn["arguments"] {
                        argsJSON = OraMcpJSONValue.fromFoundationObject(argObj).toCompactJSONString()
                    } else {
                        argsJSON = "{}"
                    }
                    calls.append(OraAIToolCallRequest(id: callID, name: name, argumentsJSON: argsJSON))
                }
            }

            let model = (root["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackModelID
            return OraAIChatTurnResult(content: content, toolCalls: calls, modelID: model, provider: provider)

        case .anthropic:
            guard let blocks = root["content"] as? [[String: Any]] else {
                throw OraAIClientError.invalidResponse("缺少 Anthropic content 陣列")
            }
            var textParts: [String] = []
            var calls: [OraAIToolCallRequest] = []
            for (index, block) in blocks.enumerated() {
                let blockType = block["type"] as? String
                if blockType == "text", let text = block["text"] as? String {
                    textParts.append(text)
                } else if blockType == "tool_use",
                          let name = block["name"] as? String,
                          !name.isEmpty {
                    let callID = (block["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                        ?? "toolu_\(index)_\(UUID().uuidString.prefix(8))"
                    let inputJSON: String
                    if let inputObj = block["input"] {
                        inputJSON = OraMcpJSONValue.fromFoundationObject(inputObj).toCompactJSONString()
                    } else {
                        inputJSON = "{}"
                    }
                    calls.append(OraAIToolCallRequest(id: callID, name: name, argumentsJSON: inputJSON))
                }
            }
            let model = (root["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackModelID
            return OraAIChatTurnResult(
                content: textParts.joined(),
                toolCalls: calls,
                modelID: model,
                provider: provider
            )

        case .gemini:
            guard let candidates = root["candidates"] as? [[String: Any]],
                  let first = candidates.first,
                  let contentObj = first["content"] as? [String: Any],
                  let parts = contentObj["parts"] as? [[String: Any]]
            else {
                throw OraAIClientError.invalidResponse("缺少 Gemini candidates[0].content.parts")
            }
            var textParts: [String] = []
            var calls: [OraAIToolCallRequest] = []
            for (index, part) in parts.enumerated() {
                if let text = part["text"] as? String {
                    textParts.append(text)
                }
                if let fnCall = part["functionCall"] as? [String: Any],
                   let name = fnCall["name"] as? String,
                   !name.isEmpty {
                    let callID = (fnCall["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                        ?? "gemini_call_\(index)_\(UUID().uuidString.prefix(8))"
                    let argsJSON: String
                    if let argsObj = fnCall["args"] {
                        argsJSON = OraMcpJSONValue.fromFoundationObject(argsObj).toCompactJSONString()
                    } else {
                        argsJSON = "{}"
                    }
                    calls.append(OraAIToolCallRequest(id: callID, name: name, argumentsJSON: argsJSON))
                }
            }
            let model = (root["modelVersion"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackModelID
            return OraAIChatTurnResult(
                content: textParts.joined(),
                toolCalls: calls,
                modelID: model,
                provider: provider
            )

        case .ollama:
            guard let message = root["message"] as? [String: Any] else {
                throw OraAIClientError.invalidResponse("缺少 Ollama message")
            }
            let text = (message["content"] as? String) ?? ""
            var calls: [OraAIToolCallRequest] = []
            if let rawCalls = message["tool_calls"] as? [[String: Any]] {
                for (index, item) in rawCalls.enumerated() {
                    guard let fn = item["function"] as? [String: Any],
                          let name = fn["name"] as? String,
                          !name.isEmpty
                    else {
                        continue
                    }
                    let callID = (item["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                        ?? "ollama_call_\(index)_\(UUID().uuidString.prefix(8))"
                    let argsJSON: String
                    if let argsStr = fn["arguments"] as? String {
                        argsJSON = argsStr
                    } else if let argsObj = fn["arguments"] {
                        argsJSON = OraMcpJSONValue.fromFoundationObject(argsObj).toCompactJSONString()
                    } else {
                        argsJSON = "{}"
                    }
                    calls.append(OraAIToolCallRequest(id: callID, name: name, argumentsJSON: argsJSON))
                }
            }
            let model = (root["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackModelID
            return OraAIChatTurnResult(content: text, toolCalls: calls, modelID: model, provider: provider)
        }
    }

    /// Runs a real bounded multi-round LLM ↔ external MCP tool-calling loop (capped at `maxRounds <= 8`),
    /// honoring immediate `Task` cancellation between rounds and tool invocations.
    public func runToolCallingLoop(
        provider: OraAIProvider,
        modelID: String,
        messages: [OraAIMessage],
        tools: [OraAIToolDefinition],
        temperature: Double? = nil,
        maxTokens: Int? = nil,
        maxRounds: Int = OraAIClient.maxToolCallingRounds,
        apiKey: RedactedSecretValue? = nil,
        baseURLOverride: String? = nil,
        zdrEnforced: Bool = false,
        toolExecutor: @Sendable (OraAIToolCallRequest) async throws -> OraAIToolExecutionOutcome
    ) async throws -> OraAIChatResponse {
        let clampedRounds = min(max(maxRounds, 1), Self.maxToolCallingRounds)
        var turns: [OraAIConversationWireTurn] = messages.map { msg in
            switch msg.role {
            case .system:
                return .system(msg.content)
            case .user:
                return .user(msg.content)
            case .assistant:
                return .assistant(text: msg.content, toolCalls: [])
            }
        }

        var lastModelID = modelID
        var lastAssistantText = ""

        for round in 1...clampedRounds {
            try Task.checkCancellation()

            let allowToolsThisRound = !tools.isEmpty && round < clampedRounds
            let request = try buildChatRequestWithTools(
                provider: provider,
                modelID: modelID,
                turns: turns,
                tools: allowToolsThisRound ? tools : [],
                temperature: temperature,
                maxTokens: maxTokens,
                apiKey: apiKey,
                baseURLOverride: baseURLOverride,
                zdrEnforced: zdrEnforced
            )

            let response = try await transport.data(for: request)
            try Task.checkCancellation()

            guard (200...299).contains(response.statusCode) else {
                throw OraAIClientError.httpError(
                    statusCode: response.statusCode,
                    message: Self.extractErrorMessage(from: response.body)
                )
            }

            let turnResult = try Self.parseToolCallTurnResponse(
                provider: provider,
                data: response.body,
                fallbackModelID: modelID
            )
            lastModelID = turnResult.modelID
            if !turnResult.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lastAssistantText = turnResult.content
            }

            // No tool calls -> final answer reached!
            if turnResult.toolCalls.isEmpty {
                return OraAIChatResponse(
                    content: turnResult.content,
                    modelID: turnResult.modelID,
                    provider: provider
                )
            }

            turns.append(.assistant(text: turnResult.content, toolCalls: turnResult.toolCalls))

            for call in turnResult.toolCalls {
                try Task.checkCancellation()
                let outcome = try await toolExecutor(call)
                try Task.checkCancellation()

                let boundedResult: String
                if outcome.content.count > Self.maxToolResultCharacters {
                    boundedResult = String(outcome.content.prefix(Self.maxToolResultCharacters)) + "\n...(工具回傳已截斷)"
                } else {
                    boundedResult = outcome.content
                }
                turns.append(
                    .toolResult(
                        callID: call.id,
                        toolName: call.name,
                        content: boundedResult,
                        isError: outcome.isError
                    )
                )
            }
        }

        return OraAIChatResponse(
            content: lastAssistantText.isEmpty ? "已達最多 \(clampedRounds) 輪工具呼叫上限，請檢視上方工具執行結果。" : lastAssistantText,
            modelID: lastModelID,
            provider: provider
        )
    }

    // MARK: - Private Provider Tool-Calling Request Builders

    private func buildOpenAICompatibleToolRequest(
        provider: OraAIProvider,
        baseURL: String,
        modelID: String,
        turns: [OraAIConversationWireTurn],
        tools: [OraAIToolDefinition],
        temperature: Double?,
        maxTokens: Int?,
        apiKey: String?,
        zdrEnforced: Bool
    ) throws -> URLRequest {
        let endpointString = baseURL.lowercased().hasSuffix("/chat/completions")
            ? baseURL
            : "\(baseURL)/chat/completions"
        guard let url = URL(string: endpointString) else {
            throw OraAIClientError.invalidEndpointURL(endpointString)
        }

        var request = URLRequest(url: url, timeoutInterval: Self.defaultRequestTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        if provider == .openRouter {
            request.setValue(Self.openRouterReferer, forHTTPHeaderField: "HTTP-Referer")
            request.setValue(Self.openRouterTitle, forHTTPHeaderField: "X-Title")
        }

        var wireMessages: [[String: Any]] = []
        for turn in turns {
            switch turn {
            case .system(let text):
                wireMessages.append(["role": "system", "content": text])
            case .user(let text):
                wireMessages.append(["role": "user", "content": text])
            case .assistant(let text, let toolCalls):
                var obj: [String: Any] = ["role": "assistant"]
                if !text.isEmpty || toolCalls.isEmpty {
                    obj["content"] = text
                }
                if !toolCalls.isEmpty {
                    obj["tool_calls"] = toolCalls.map { call -> [String: Any] in
                        [
                            "id": call.id,
                            "type": "function",
                            "function": [
                                "name": call.name,
                                "arguments": call.argumentsJSON,
                            ],
                        ]
                    }
                }
                wireMessages.append(obj)
            case .toolResult(let callID, let toolName, let content, _):
                wireMessages.append([
                    "role": "tool",
                    "tool_call_id": callID,
                    "name": toolName,
                    "content": content,
                ])
            }
        }

        var body: [String: Any] = [
            "model": modelID,
            "messages": wireMessages,
            "stream": false,
        ]
        if !tools.isEmpty {
            body["tools"] = tools.map { tool -> [String: Any] in
                [
                    "type": "function",
                    "function": [
                        "name": tool.name,
                        "description": tool.description,
                        "parameters": tool.parametersSchema.toFoundationObject(),
                    ],
                ]
            }
            body["tool_choice"] = "auto"
        }
        if let temperature {
            body["temperature"] = temperature
        }
        if let maxTokens {
            body["max_tokens"] = maxTokens
        }
        if provider == .openRouter && zdrEnforced {
            body["provider"] = [
                "data_collection": "deny",
                "zdr": true,
            ]
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func buildAnthropicToolRequest(
        baseURL: String,
        modelID: String,
        turns: [OraAIConversationWireTurn],
        tools: [OraAIToolDefinition],
        temperature: Double?,
        maxTokens: Int?,
        apiKey: String?
    ) throws -> URLRequest {
        let endpointString = baseURL.lowercased().hasSuffix("/messages")
            ? baseURL
            : "\(baseURL)/messages"
        guard let url = URL(string: endpointString) else {
            throw OraAIClientError.invalidEndpointURL(endpointString)
        }

        var request = URLRequest(url: url, timeoutInterval: Self.defaultRequestTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.anthropicVersion, forHTTPHeaderField: "anthropic-version")
        if let apiKey {
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        }

        var systemParts: [String] = []
        var wireMessages: [[String: Any]] = []
        var pendingToolResults: [[String: Any]] = []

        func flushToolResultsIfNeeded() {
            guard !pendingToolResults.isEmpty else { return }
            wireMessages.append([
                "role": "user",
                "content": pendingToolResults,
            ])
            pendingToolResults.removeAll()
        }

        for turn in turns {
            switch turn {
            case .system(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    systemParts.append(trimmed)
                }
            case .user(let text):
                flushToolResultsIfNeeded()
                wireMessages.append(["role": "user", "content": text])
            case .assistant(let text, let toolCalls):
                flushToolResultsIfNeeded()
                if toolCalls.isEmpty {
                    wireMessages.append(["role": "assistant", "content": text])
                } else {
                    var blocks: [[String: Any]] = []
                    if !text.isEmpty {
                        blocks.append(["type": "text", "text": text])
                    }
                    for call in toolCalls {
                        let parsed = OraMcpJSONValue.parseJSONString(call.argumentsJSON)
                        let inputObj = parsed.objectValue != nil ? parsed.toFoundationObject() : [String: Any]()
                        blocks.append([
                            "type": "tool_use",
                            "id": call.id,
                            "name": call.name,
                            "input": inputObj,
                        ])
                    }
                    wireMessages.append(["role": "assistant", "content": blocks])
                }
            case .toolResult(let callID, _, let content, let isError):
                var block: [String: Any] = [
                    "type": "tool_result",
                    "tool_use_id": callID,
                    "content": content,
                ]
                if isError {
                    block["is_error"] = true
                }
                pendingToolResults.append(block)
            }
        }
        flushToolResultsIfNeeded()

        var body: [String: Any] = [
            "model": modelID,
            "max_tokens": maxTokens ?? Self.defaultAnthropicMaxTokens,
            "messages": wireMessages,
            "stream": false,
        ]
        if !systemParts.isEmpty {
            body["system"] = systemParts.joined(separator: "\n\n")
        }
        if !tools.isEmpty {
            body["tools"] = tools.map { tool -> [String: Any] in
                [
                    "name": tool.name,
                    "description": tool.description,
                    "input_schema": tool.parametersSchema.toFoundationObject(),
                ]
            }
        }
        if let temperature {
            body["temperature"] = temperature
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func buildGeminiToolRequest(
        baseURL: String,
        modelID: String,
        turns: [OraAIConversationWireTurn],
        tools: [OraAIToolDefinition],
        temperature: Double?,
        maxTokens: Int?,
        apiKey: String?
    ) throws -> URLRequest {
        let normalizedModel = modelID.hasPrefix("models/")
            ? String(modelID.dropFirst("models/".count))
            : modelID
        guard let encodedModel = normalizedModel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              !encodedModel.isEmpty
        else {
            throw OraAIClientError.emptyModelID
        }

        let endpointString = "\(baseURL)/models/\(encodedModel):generateContent"
        guard let url = URL(string: endpointString) else {
            throw OraAIClientError.invalidEndpointURL(endpointString)
        }

        var request = URLRequest(url: url, timeoutInterval: Self.defaultRequestTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey {
            request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        }

        var systemParts: [String] = []
        var contents: [[String: Any]] = []
        var pendingFunctionResponses: [[String: Any]] = []

        func flushFunctionResponsesIfNeeded() {
            guard !pendingFunctionResponses.isEmpty else { return }
            contents.append([
                "role": "user",
                "parts": pendingFunctionResponses,
            ])
            pendingFunctionResponses.removeAll()
        }

        for turn in turns {
            switch turn {
            case .system(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    systemParts.append(trimmed)
                }
            case .user(let text):
                flushFunctionResponsesIfNeeded()
                contents.append(["role": "user", "parts": [["text": text]]])
            case .assistant(let text, let toolCalls):
                flushFunctionResponsesIfNeeded()
                var parts: [[String: Any]] = []
                if !text.isEmpty {
                    parts.append(["text": text])
                }
                for call in toolCalls {
                    let parsed = OraMcpJSONValue.parseJSONString(call.argumentsJSON)
                    let argsObj = parsed.objectValue != nil ? parsed.toFoundationObject() : [String: Any]()
                    parts.append([
                        "functionCall": [
                            "name": call.name,
                            "args": argsObj,
                        ],
                    ])
                }
                if !parts.isEmpty {
                    contents.append(["role": "model", "parts": parts])
                }
            case .toolResult(_, let toolName, let content, let isError):
                pendingFunctionResponses.append([
                    "functionResponse": [
                        "name": toolName,
                        "response": [
                            "result": content,
                            "isError": isError,
                        ],
                    ],
                ])
            }
        }
        flushFunctionResponsesIfNeeded()

        var body: [String: Any] = [
            "contents": contents,
        ]
        if !systemParts.isEmpty {
            body["systemInstruction"] = [
                "parts": [["text": systemParts.joined(separator: "\n\n")]],
            ]
        }
        if !tools.isEmpty {
            let declarations: [[String: Any]] = tools.map { tool in
                [
                    "name": tool.name,
                    "description": tool.description,
                    "parameters": tool.parametersSchema.sanitizedForGeminiSchema().toFoundationObject(),
                ]
            }
            body["tools"] = [
                ["functionDeclarations": declarations],
            ]
        }
        var generationConfig: [String: Any] = [:]
        if let temperature {
            generationConfig["temperature"] = temperature
        }
        if let maxTokens {
            generationConfig["maxOutputTokens"] = maxTokens
        }
        if !generationConfig.isEmpty {
            body["generationConfig"] = generationConfig
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func buildOllamaToolRequest(
        baseURL: String,
        modelID: String,
        turns: [OraAIConversationWireTurn],
        tools: [OraAIToolDefinition],
        temperature: Double?,
        maxTokens: Int?,
        apiKey: String?
    ) throws -> URLRequest {
        let endpointString = baseURL.lowercased().hasSuffix("/api/chat")
            ? baseURL
            : "\(baseURL)/api/chat"
        guard let url = URL(string: endpointString) else {
            throw OraAIClientError.invalidEndpointURL(endpointString)
        }

        var request = URLRequest(url: url, timeoutInterval: Self.defaultRequestTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        var wireMessages: [[String: Any]] = []
        for turn in turns {
            switch turn {
            case .system(let text):
                wireMessages.append(["role": "system", "content": text])
            case .user(let text):
                wireMessages.append(["role": "user", "content": text])
            case .assistant(let text, let toolCalls):
                var obj: [String: Any] = ["role": "assistant", "content": text]
                if !toolCalls.isEmpty {
                    obj["tool_calls"] = toolCalls.map { call -> [String: Any] in
                        let parsed = OraMcpJSONValue.parseJSONString(call.argumentsJSON)
                        let argsObj = parsed.objectValue != nil ? parsed.toFoundationObject() : [String: Any]()
                        return [
                            "function": [
                                "name": call.name,
                                "arguments": argsObj,
                            ],
                        ]
                    }
                }
                wireMessages.append(obj)
            case .toolResult(_, _, let content, _):
                wireMessages.append(["role": "tool", "content": content])
            }
        }

        var body: [String: Any] = [
            "model": modelID,
            "messages": wireMessages,
            "stream": false,
        ]
        if !tools.isEmpty {
            body["tools"] = tools.map { tool -> [String: Any] in
                [
                    "type": "function",
                    "function": [
                        "name": tool.name,
                        "description": tool.description,
                        "parameters": tool.parametersSchema.toFoundationObject(),
                    ],
                ]
            }
        }
        var options: [String: Any] = [:]
        if let temperature {
            options["temperature"] = temperature
        }
        if let maxTokens {
            options["num_predict"] = maxTokens
        }
        if !options.isEmpty {
            body["options"] = options
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }
}

// MARK: - OpenRouter `/api/v1/models` Decodable Schemas

private struct OpenRouterModelsEnvelope: Decodable {
    let data: [OpenRouterModelEntry]
}

private struct OpenRouterModelEntry: Decodable {
    let id: String
    let name: String?
    let description: String?
    let contextLength: Int?
    let pricing: OpenRouterModelPricing?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case description
        case contextLength = "context_length"
        case pricing
    }
}

private struct OpenRouterModelPricing: Decodable {
    let prompt: FlexiblePriceString?
    let completion: FlexiblePriceString?
}

private struct FlexiblePriceString: Decodable {
    let stringValue: String

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            self.stringValue = str
        } else if let dbl = try? container.decode(Double.self) {
            self.stringValue = String(dbl)
        } else if let intVal = try? container.decode(Int.self) {
            self.stringValue = String(intVal)
        } else {
            self.stringValue = ""
        }
    }
}
