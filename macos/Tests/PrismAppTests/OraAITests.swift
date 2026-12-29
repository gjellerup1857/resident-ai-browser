import AppKit
import Foundation
import os
import PrismAppCore
import PrismCoreService
import PrismSecurity
import Testing

// ============================================================================
// Project Prism for macOS — Ora AI Unit & Security Invariant Tests
// ============================================================================

/// Thread-safe stub HTTP transport for deterministic `OraAIClient` testing without live network calls.
private final class StubOraAIHTTPTransport: OraAIHTTPTransport, Sendable {
    private struct State: Sendable {
        var recordedRequests: [URLRequest] = []
        var queuedDataResponses: [Result<OraAIHTTPResponse, Error>] = []
        var nextDataResponse: Result<OraAIHTTPResponse, Error> = .failure(
            OraAIClientError.networkFailure("stub not configured")
        )
        var nextStreamEvents: [OraAIHTTPStreamEvent] = []
        var streamError: Error?
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    func setDataResponse(_ result: Result<OraAIHTTPResponse, Error>) {
        state.withLock {
            $0.queuedDataResponses.removeAll()
            $0.nextDataResponse = result
        }
    }

    func enqueueDataResponses(_ results: [Result<OraAIHTTPResponse, Error>]) {
        state.withLock { $0.queuedDataResponses.append(contentsOf: results) }
    }

    func setStreamEvents(_ events: [OraAIHTTPStreamEvent], error: Error? = nil) {
        state.withLock {
            $0.nextStreamEvents = events
            $0.streamError = error
        }
    }

    var recordedRequests: [URLRequest] {
        state.withLock { $0.recordedRequests }
    }

    func data(for request: URLRequest) async throws -> OraAIHTTPResponse {
        let outcome = state.withLock { state -> Result<OraAIHTTPResponse, Error> in
            state.recordedRequests.append(request)
            if !state.queuedDataResponses.isEmpty {
                return state.queuedDataResponses.removeFirst()
            }
            return state.nextDataResponse
        }
        return try outcome.get()
    }

    func stream(for request: URLRequest) -> AsyncThrowingStream<OraAIHTTPStreamEvent, Error> {
        let snapshot = state.withLock { state -> ([OraAIHTTPStreamEvent], Error?) in
            state.recordedRequests.append(request)
            return (state.nextStreamEvents, state.streamError)
        }
        return AsyncThrowingStream { continuation in
            for event in snapshot.0 {
                continuation.yield(event)
            }
            if let error = snapshot.1 {
                continuation.finish(throwing: error)
            } else {
                continuation.finish()
            }
        }
    }
}

@Suite("Ora AI Models, Multi-Provider Client & Zero-Plaintext Security Tests")
@MainActor
struct OraAITests {

    // MARK: - 1. OpenRouter `:free` Models JSON Parsing & Live Fetch

    @Test("Parses and filters OpenRouter /api/v1/models JSON for :free and zero-priced models only")
    func parseOpenRouterFreeModelsFiltersCorrectly() async throws {
        let sampleJSON = """
        {
          "data": [
            {
              "id": "openai/gpt-4o",
              "name": "OpenAI: GPT-4o",
              "context_length": 128000,
              "pricing": { "prompt": "0.0000025", "completion": "0.00001" }
            },
            {
              "id": "meta-llama/llama-3.3-70b-instruct:free",
              "name": "Meta: Llama 3.3 70B Instruct (free)",
              "context_length": 131072,
              "pricing": { "prompt": "0", "completion": "0" }
            },
            {
              "id": "custom/zero-priced-model",
              "name": "Zero Priced Experimental",
              "context_length": 64000,
              "pricing": { "prompt": "0.0", "completion": "0.00" }
            },
            {
              "id": "google/gemma-3-27b-it:free",
              "name": "Google: Gemma 3 27B IT (free)",
              "context_length": 131072,
              "pricing": { "prompt": "0", "completion": "0" }
            },
            {
              "id": "google/gemma-3-27b-it:free",
              "name": "Duplicate Entry",
              "context_length": 131072,
              "pricing": { "prompt": "0", "completion": "0" }
            },
            {
              "id": "anthropic/claude-3.5-sonnet",
              "name": "Anthropic: Claude 3.5 Sonnet",
              "context_length": 200000,
              "pricing": { "prompt": "0.000003", "completion": "0.000015" }
            },
            {
              "id": "   ",
              "name": "Invalid Blank ID",
              "pricing": { "prompt": "0", "completion": "0" }
            },
            {
              "id": "mistralai/mistral-free-tag:free",
              "name": "Mistral Tagged Free",
              "context_length": 32768
            }
          ]
        }
        """
        let data = try #require(sampleJSON.data(using: .utf8))
        let parsed = try OraAIClient.parseOpenRouterFreeModels(from: data)

        // Should keep exactly 4 unique free models and drop paid & blank entries.
        #expect(parsed.count == 4)
        let ids = parsed.map(\.id)
        #expect(!ids.contains("openai/gpt-4o"))
        #expect(!ids.contains("anthropic/claude-3.5-sonnet"))
        #expect(ids.contains("meta-llama/llama-3.3-70b-instruct:free"))
        #expect(ids.contains("google/gemma-3-27b-it:free"))
        #expect(ids.contains("custom/zero-priced-model"))
        #expect(ids.contains("mistralai/mistral-free-tag:free"))

        // Curated built-in favorites must appear before alphabetical extra free models.
        #expect(parsed[0].id == "meta-llama/llama-3.3-70b-instruct:free")
        #expect(parsed[1].id == "google/gemma-3-27b-it:free")
        #expect(parsed.allSatisfy { $0.provider == .openRouter && $0.isFree })

        // Verify live fetch dispatches GET https://openrouter.ai/api/v1/models with expected headers.
        let transport = StubOraAIHTTPTransport()
        transport.setDataResponse(.success(OraAIHTTPResponse(statusCode: 200, contentType: "application/json", body: data)))
        let client = OraAIClient(transport: transport)
        let fetched = try await client.fetchOpenRouterFreeModels(
            apiKey: RedactedSecretValue(utf8String: "sk-or-v1-unit-test-key")
        )
        #expect(fetched.count == 4)

        let req = try #require(transport.recordedRequests.first)
        #expect(req.httpMethod == "GET")
        #expect(req.url?.absoluteString == "https://openrouter.ai/api/v1/models")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer sk-or-v1-unit-test-key")
        #expect(req.value(forHTTPHeaderField: "HTTP-Referer") == OraAIClient.openRouterReferer)
        #expect(req.value(forHTTPHeaderField: "X-Title") == OraAIClient.openRouterTitle)
    }

    // MARK: - 2. Multi-Provider Request Construction (OpenRouter / OpenAI / Anthropic / Gemini / DeepSeek / Groq / Ollama)

    @Test("Builds wire-compliant headers, URLs, and JSON bodies for OpenRouter, OpenAI, Anthropic, Gemini, DeepSeek, Groq, and Ollama")
    func multiProviderRequestConstruction() throws {
        let client = OraAIClient(transport: StubOraAIHTTPTransport())
        let messages: [OraAIMessage] = [
            OraAIMessage(role: .system, content: "回答請簡潔。"),
            OraAIMessage(role: .user, content: "什麼是 Swift 6？"),
            OraAIMessage(role: .assistant, content: "Swift 6 強化了資料競爭安全檢查。"),
            OraAIMessage(role: .user, content: "舉一個例子。"),
        ]

        // 1. OpenRouter (Bearer + HTTP-Referer + X-Title + ZDR provider flag)
        let openRouterReq = try client.buildChatRequest(
            provider: .openRouter,
            modelID: "meta-llama/llama-3.3-70b-instruct:free",
            messages: messages,
            temperature: 0.4,
            maxTokens: 512,
            stream: true,
            apiKey: RedactedSecretValue(utf8String: "sk-or-v1-abc"),
            zdrEnforced: true
        )
        #expect(openRouterReq.httpMethod == "POST")
        #expect(openRouterReq.url?.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
        #expect(openRouterReq.value(forHTTPHeaderField: "Authorization") == "Bearer sk-or-v1-abc")
        #expect(openRouterReq.value(forHTTPHeaderField: "HTTP-Referer") == "https://projectprism.app")
        #expect(openRouterReq.value(forHTTPHeaderField: "X-Title") == "Prism Ora AI")
        let orBody = try decodeJSONObject(openRouterReq.httpBody)
        #expect(orBody["model"] as? String == "meta-llama/llama-3.3-70b-instruct:free")
        #expect(orBody["stream"] as? Bool == true)
        #expect((orBody["messages"] as? [[String: Any]])?.count == 4)
        let orProvider = try #require(orBody["provider"] as? [String: Any])
        #expect(orProvider["data_collection"] as? String == "deny")
        #expect(orProvider["zdr"] as? Bool == true)

        // 2. OpenAI
        let openAIReq = try client.buildChatRequest(
            provider: .openAI,
            modelID: "gpt-4o-mini",
            messages: messages,
            temperature: 0.3,
            stream: false,
            apiKey: RedactedSecretValue(utf8String: "sk-openai-xyz")
        )
        #expect(openAIReq.url?.absoluteString == "https://api.openai.com/v1/chat/completions")
        #expect(openAIReq.value(forHTTPHeaderField: "Authorization") == "Bearer sk-openai-xyz")
        #expect(openAIReq.value(forHTTPHeaderField: "HTTP-Referer") == nil)
        let openAIBody = try decodeJSONObject(openAIReq.httpBody)
        #expect(openAIBody["model"] as? String == "gpt-4o-mini")
        #expect(openAIBody["stream"] as? Bool == false)

        // 3. Anthropic (`x-api-key`, `anthropic-version: 2023-06-01`, top-level `system`)
        let anthropicReq = try client.buildChatRequest(
            provider: .anthropic,
            modelID: "claude-3-5-sonnet-latest",
            messages: messages,
            temperature: 0.2,
            maxTokens: 1024,
            stream: true,
            apiKey: RedactedSecretValue(utf8String: "sk-ant-123")
        )
        #expect(anthropicReq.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(anthropicReq.value(forHTTPHeaderField: "x-api-key") == "sk-ant-123")
        #expect(anthropicReq.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
        #expect(anthropicReq.value(forHTTPHeaderField: "Authorization") == nil)
        let antBody = try decodeJSONObject(anthropicReq.httpBody)
        #expect(antBody["model"] as? String == "claude-3-5-sonnet-latest")
        #expect(antBody["system"] as? String == "回答請簡潔。")
        #expect(antBody["max_tokens"] as? Int == 1024)
        let antMessages = try #require(antBody["messages"] as? [[String: Any]])
        #expect(antMessages.count == 3)
        #expect(antMessages.allSatisfy { ($0["role"] as? String) != "system" })

        // 4. Google Gemini (`:generateContent` & `:streamGenerateContent?alt=sse`, `x-goog-api-key` header)
        let geminiReq = try client.buildChatRequest(
            provider: .gemini,
            modelID: "gemini-2.5-flash",
            messages: messages,
            temperature: 0.5,
            maxTokens: 768,
            stream: false,
            apiKey: RedactedSecretValue(utf8String: "AIza-secret-gemini")
        )
        #expect(
            geminiReq.url?.absoluteString
                == "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent"
        )
        // Security invariant: Gemini API key is placed in `x-goog-api-key` header, NEVER in URL query string.
        #expect(geminiReq.value(forHTTPHeaderField: "x-goog-api-key") == "AIza-secret-gemini")
        #expect(!(geminiReq.url?.absoluteString.contains("AIza-secret-gemini") ?? true))
        let geminiBody = try decodeJSONObject(geminiReq.httpBody)
        let geminiContents = try #require(geminiBody["contents"] as? [[String: Any]])
        #expect(geminiContents.count == 3)
        #expect(geminiContents[0]["role"] as? String == "user")
        #expect(geminiContents[1]["role"] as? String == "model")
        let sysInstruction = try #require(geminiBody["systemInstruction"] as? [String: Any])
        let sysParts = try #require(sysInstruction["parts"] as? [[String: Any]])
        #expect(sysParts.first?["text"] as? String == "回答請簡潔。")

        let geminiStreamReq = try client.buildChatRequest(
            provider: .gemini,
            modelID: "models/gemini-2.5-flash",
            messages: messages,
            stream: true,
            apiKey: RedactedSecretValue(utf8String: "AIza-secret-gemini")
        )
        #expect(
            geminiStreamReq.url?.absoluteString
                == "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse"
        )

        // 5. DeepSeek & Groq
        let deepSeekReq = try client.buildChatRequest(
            provider: .deepSeek,
            modelID: "deepseek-chat",
            messages: messages,
            stream: false,
            apiKey: RedactedSecretValue(utf8String: "sk-ds-999")
        )
        #expect(deepSeekReq.url?.absoluteString == "https://api.deepseek.com/v1/chat/completions")
        #expect(deepSeekReq.value(forHTTPHeaderField: "Authorization") == "Bearer sk-ds-999")

        let groqReq = try client.buildChatRequest(
            provider: .groq,
            modelID: "llama-3.3-70b-versatile",
            messages: messages,
            stream: false,
            apiKey: RedactedSecretValue(utf8String: "gsk_777")
        )
        #expect(groqReq.url?.absoluteString == "https://api.groq.com/openai/v1/chat/completions")
        #expect(groqReq.value(forHTTPHeaderField: "Authorization") == "Bearer gsk_777")

        // 6. Local Ollama (no API key required)
        let ollamaReq = try client.buildChatRequest(
            provider: .ollama,
            modelID: "qwen2.5:14b",
            messages: messages,
            temperature: 0.6,
            stream: true,
            apiKey: nil,
            baseURLOverride: "http://127.0.0.1:11434/"
        )
        #expect(ollamaReq.url?.absoluteString == "http://127.0.0.1:11434/api/chat")
        #expect(ollamaReq.value(forHTTPHeaderField: "Authorization") == nil)
        let ollamaBody = try decodeJSONObject(ollamaReq.httpBody)
        #expect(ollamaBody["model"] as? String == "qwen2.5:14b")
        #expect(ollamaBody["stream"] as? Bool == true)
    }

    // MARK: - 3. Missing API Key Handling (Zero Mock / Fabricated Replies)

    @Test("Missing API key throws guided error and never fabricates assistant messages")
    func missingAPIKeySurfacesGuidedErrorWithoutMockReply() async throws {
        let client = OraAIClient(transport: StubOraAIHTTPTransport())
        let prompt = [OraAIMessage(role: .user, content: "Hello")]

        for provider in [OraAIProvider.openRouter, .openAI, .anthropic, .gemini, .deepSeek, .groq] {
            do {
                _ = try client.buildChatRequest(
                    provider: provider,
                    modelID: provider.defaultModelID,
                    messages: prompt,
                    apiKey: nil
                )
                Issue.record("Expected missingAPIKey error for \(provider.rawValue)")
            } catch let error as OraAIClientError {
                #expect(error == .missingAPIKey(provider: provider))
            }
        }

        // Verify ViewModel surfaces missingKeyProvider and adds zero fabricated messages.
        let suiteName = "com.projectprism.oraai.test.missingkey.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let store = OraAIConfigStore(
            keychainStore: keychain,
            userDefaults: defaults,
            notificationCenter: NotificationCenter()
        )
        let vm = OraAIViewModel(configStore: store, client: client)

        vm.inputText = "請幫我整理今天的新聞"
        vm.sendCurrentInput()

        #expect(vm.missingKeyProvider == .openRouter)
        #expect(vm.errorMessage?.contains("OpenRouter") == true)
        #expect(vm.activeConversation.messages.isEmpty)
        #expect(vm.isGenerating == false)
    }

    // MARK: - 4. Keychain Reuse & Zero-Plaintext Persistence Audit

    @Test("Persisting Ora AI config and saving keys writes ZERO plaintext API keys to UserDefaults")
    func configPersistenceContainsZeroPlaintextSecrets() throws {
        let suiteName = "com.projectprism.oraai.test.zerosecret.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let store = OraAIConfigStore(
            keychainStore: keychain,
            userDefaults: defaults,
            notificationCenter: NotificationCenter()
        )

        // Verify 1:1 Keychain identifier parity with SettingsViewModel / PrismSecurity.
        #expect(OraAIProvider.openRouter.secretKeyIdentifier == .openRouterOAuthToken)
        #expect(OraAIProvider.openAI.secretKeyIdentifier == .openAiApiKey)
        #expect(OraAIProvider.anthropic.secretKeyIdentifier == .anthropicApiKey)
        #expect(OraAIProvider.gemini.secretKeyIdentifier == .geminiApiKey)
        #expect(OraAIProvider.deepSeek.secretKeyIdentifier == .deepSeekApiKey)
        #expect(OraAIProvider.groq.secretKeyIdentifier == .groqApiKey)
        #expect(OraAIProvider.ollama.secretKeyIdentifier == nil)

        let secretFixtures: [(OraAIProvider, String)] = [
            (.openRouter, "sk-or-v1-ora-secret-token-111222"),
            (.openAI, "sk-proj-ora-secret-openai-333444"),
            (.anthropic, "sk-ant-ora-secret-claude-555666"),
            (.gemini, "AIzaSyOraSecretGemini777888"),
            (.deepSeek, "sk-deepseek-ora-secret-999000"),
            (.groq, "gsk_ora_secret_groq_123456"),
            (.customOpenAICompatible, "bearer-custom-ora-secret-654321"),
        ]

        for (provider, secret) in secretFixtures {
            try store.saveAPIKey(secret, for: provider)
            #expect(store.hasStoredAPIKey(for: provider) == true)
            let loaded = try store.loadAPIKey(for: provider)
            #expect(loaded?.exposeUTF8String() == secret)
            #expect(String(describing: try #require(loaded)) == RedactedSecretValue.redactedPlaceholder)
        }

        // Persist non-secret preferences & conversation history.
        store.setSelectedModel(provider: .openRouter, modelID: "google/gemma-3-27b-it:free")
        store.setCustomModelID("qwen/qwen-2.5-72b-instruct:free")
        store.setTemperature(0.4)
        store.setIncludePageContextByDefault(false)
        #expect(store.saveOllamaEndpoint("http://user:password@127.0.0.1:11434") == false)
        #expect(store.saveOllamaEndpoint("http://127.0.0.1:11434") == true)
        #expect(defaults.string(forKey: OraAIConfigStore.Keys.sharedOllamaEndpoint) == "http://127.0.0.1:11434")

        store.upsertConversation(
            OraAIConversation(
                title: "Swift 測試",
                messages: [OraAIMessage(role: .user, content: "測試持久化")],
                provider: .openRouter,
                modelID: "google/gemma-3-27b-it:free"
            )
        )

        // Rehydrate from the same UserDefaults + Keychain and confirm preferences persisted.
        let reloaded = OraAIConfigStore(
            keychainStore: keychain,
            userDefaults: defaults,
            notificationCenter: NotificationCenter()
        )
        #expect(reloaded.settings.selectedProvider == .openRouter)
        #expect(reloaded.settings.selectedModelID == "google/gemma-3-27b-it:free")
        #expect(reloaded.settings.customModelID == "qwen/qwen-2.5-72b-instruct:free")
        #expect(reloaded.settings.effectiveModelID == "qwen/qwen-2.5-72b-instruct:free")
        #expect(reloaded.settings.includePageContextByDefault == false)
        #expect(reloaded.conversations.count == 1)

        // Audit every single entry stored inside the UserDefaults domain for ZERO secret leakage.
        let persistedDomain = defaults.persistentDomain(forName: suiteName) ?? [:]
        let flattenedDump = Self.flattenPlistValue(persistedDomain)
        for (_, secret) in secretFixtures {
            #expect(!flattenedDump.contains(secret), "Plaintext API key leaked into UserDefaults!")
        }

        // Clearing conversations must preserve Keychain API keys.
        reloaded.clearAllConversations()
        #expect(reloaded.conversations.isEmpty)
        #expect(try reloaded.loadAPIKey(for: .openRouter)?.exposeUTF8String() == "sk-or-v1-ora-secret-token-111222")
    }

    // MARK: - 5. Streaming Response Assembly, Zero-AI Guard & Hosting View Smoke Test

    @Test("Streams SSE chunks into conversation and blocks page context on Zero-AI domains")
    func streamingAndZeroAIGuardBehavior() async throws {
        let suiteName = "com.projectprism.oraai.test.stream.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let store = OraAIConfigStore(
            keychainStore: keychain,
            userDefaults: defaults,
            notificationCenter: NotificationCenter()
        )
        try store.saveAPIKey("sk-or-v1-stream-key", for: .openRouter)

        let transport = StubOraAIHTTPTransport()
        transport.setStreamEvents([
            .responseMeta(statusCode: 200, contentType: "text/event-stream"),
            .line(#"data: {"model":"meta-llama/llama-3.3-70b-instruct:free","choices":[{"delta":{"content":"你好，"}}]}"#),
            .line(#"data: {"model":"meta-llama/llama-3.3-70b-instruct:free","choices":[{"delta":{"content":"這是 Ora AI。"}}]}"#),
            .line("data: [DONE]"),
        ])

        let client = OraAIClient(transport: transport)

        // Verify Zero-AI domain guard blocks financial/vault URLs and permits normal docs.
        let guardChecker = OraAIZeroAIDomainGuard()
        #expect(guardChecker.isBlocked(url: "https://online.cathaybk.com.tw/login", policy: .safeDefault) == true)
        #expect(guardChecker.isBlocked(url: "https://vault.bitwarden.com/#/vault", policy: .safeDefault) == true)
        #expect(guardChecker.isBlocked(url: "https://dashboard.stripe.com/dashboard/payments", policy: .safeDefault) == true)
        #expect(guardChecker.isBlocked(url: "https://swift.org/documentation/", policy: .safeDefault) == false)

        let allowlistedPolicy = SecurityPolicyConfig(
            zeroAiDomainsEnabled: true,
            userAllowlistDomains: ["*.cathaybk.com.tw"],
            redActionPolicy: .strict,
            crossPaneTaintTrackingEnabled: true,
            maxAgentSteps: 15,
            autoRevertMinutes: 30,
            autoRevertOnWindowClose: true
        )
        #expect(guardChecker.isBlocked(url: "https://online.cathaybk.com.tw/login", policy: allowlistedPolicy) == false)

        // Quick action on a Zero-AI banking page must be blocked without making any network request.
        let vmOnBank = OraAIViewModel(
            configStore: store,
            client: client,
            onRequestPageContext: {
                OraAIPageContext(
                    url: "https://www.cathaybk.com.tw/mybank",
                    title: "網銀帳戶",
                    markdownExcerpt: "敏感餘額資訊"
                )
            }
        )
        vmOnBank.sendQuickAction(.summarizePage)
        try await Task.sleep(for: .milliseconds(60))
        #expect(vmOnBank.isCurrentPageZeroAIBlocked == true)
        #expect(vmOnBank.errorMessage?.contains("Zero-AI") == true)
        #expect(transport.recordedRequests.isEmpty)

        // Streaming chat on a regular webpage attaches page context and assembles SSE chunks.
        let vmOnDocs = OraAIViewModel(
            configStore: store,
            client: client,
            onRequestPageContext: {
                OraAIPageContext(
                    url: "https://swift.org/blog/",
                    title: "Swift Blog",
                    markdownExcerpt: "Swift 6 concurrency overview."
                )
            }
        )
        vmOnDocs.inputText = "打個招呼"
        vmOnDocs.sendCurrentInput()
        let deadline = Date().addingTimeInterval(2.0)
        while vmOnDocs.isGenerating && Date() < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(vmOnDocs.isGenerating == false)
        #expect(vmOnDocs.activeConversation.messages.count == 2)
        #expect(vmOnDocs.activeConversation.messages[0].role == .user)
        #expect(vmOnDocs.activeConversation.messages[0].attachedPageTitle == "Swift Blog")
        #expect(vmOnDocs.activeConversation.messages[1].role == .assistant)
        #expect(vmOnDocs.activeConversation.messages[1].content == "你好，這是 Ora AI。")

        // Smoke test AppKit one-line hosting view factory.
        _ = NSApplication.shared
        let hostView = OraAISidebarHostingView.makeSidebarView(configStore: store)
        #expect(hostView.viewModel.configStore === store)
    }

    // MARK: - 6. Provider Response & Stream Delta Parsing (Anthropic / Gemini / Ollama)

    @Test("Parses non-streaming JSON and streaming deltas for Anthropic, Gemini, and Ollama")
    func parsesAnthropicGeminiAndOllamaResponses() throws {
        // Anthropic JSON + SSE
        let antData = try #require(
            #"{"model":"claude-3-5-sonnet-latest","content":[{"type":"text","text":"安安 Claude"}]}"#.data(using: .utf8)
        )
        let antResp = try OraAIClient.parseNonStreamingResponse(
            provider: .anthropic,
            data: antData,
            fallbackModelID: "claude-3-5-sonnet-latest"
        )
        #expect(antResp.content == "安安 Claude")

        let antDelta = OraAIClient.parseStreamLine(
            provider: .anthropic,
            line: #"data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"片段"}}"#
        )
        #expect(antDelta?.text == "片段")
        let antStop = OraAIClient.parseStreamLine(
            provider: .anthropic,
            line: #"data: {"type":"message_stop"}"#
        )
        #expect(antStop?.isDone == true)

        // Gemini JSON + SSE
        let gemData = try #require(
            #"{"modelVersion":"gemini-2.5-flash","candidates":[{"content":{"role":"model","parts":[{"text":"哈囉 Gemini"}]}}]}"#.data(using: .utf8)
        )
        let gemResp = try OraAIClient.parseNonStreamingResponse(
            provider: .gemini,
            data: gemData,
            fallbackModelID: "gemini-2.5-flash"
        )
        #expect(gemResp.content == "哈囉 Gemini")
        #expect(gemResp.modelID == "gemini-2.5-flash")

        let gemDelta = OraAIClient.parseStreamLine(
            provider: .gemini,
            line: #"data: {"candidates":[{"content":{"parts":[{"text":"串流測試"}]}}]}"#
        )
        #expect(gemDelta?.text == "串流測試")

        // Ollama JSON + NDJSON
        let ollamaData = try #require(
            #"{"model":"llama3.2","message":{"role":"assistant","content":"本機推論完成"},"done":true}"#.data(using: .utf8)
        )
        let ollamaResp = try OraAIClient.parseNonStreamingResponse(
            provider: .ollama,
            data: ollamaData,
            fallbackModelID: "llama3.2"
        )
        #expect(ollamaResp.content == "本機推論完成")

        let ollamaDelta = OraAIClient.parseStreamLine(
            provider: .ollama,
            line: #"{"model":"llama3.2","message":{"role":"assistant","content":"逐步"},"done":false}"#
        )
        #expect(ollamaDelta?.text == "逐步")
        #expect(ollamaDelta?.isDone == false)
    }

    // MARK: - 7. Free Models Refresh Feedback (CR-4) & Compact Model Label (CR-5b)

    @Test("Refreshing OpenRouter free models leaves no persistent success banner and surfaces dismissible error only on failure")
    func freeModelsRefreshTransientSuccessAndDismissibleFailure() async throws {
        let suiteName = "com.projectprism.oraai.test.refresh.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let store = OraAIConfigStore(
            keychainStore: keychain,
            userDefaults: defaults,
            notificationCenter: NotificationCenter()
        )
        let transport = StubOraAIHTTPTransport()
        let client = OraAIClient(transport: transport)
        let vm = OraAIViewModel(configStore: store, client: client)

        // Default compact title shows actual free model name clearly rather than bare provider name.
        #expect(vm.selectedModelCompactTitle.contains("Llama 3.3 70B"))
        #expect(vm.selectedModelCompactTitle.contains("(Free)"))

        // 1. Successful refresh updates catalog, sets transient checkmark, and leaves NO error banner.
        let payload = """
        {
          "data": [
            {
              "id": "meta-llama/llama-3.3-70b-instruct:free",
              "name": "Llama 3.3 70B Instruct (Free)",
              "context_length": 131072,
              "pricing": { "prompt": "0", "completion": "0" }
            },
            {
              "id": "google/gemma-3-27b-it:free",
              "name": "Gemma 3 27B IT (Free)",
              "context_length": 131072,
              "pricing": { "prompt": "0", "completion": "0" }
            }
          ]
        }
        """
        transport.setDataResponse(
            .success(
                OraAIHTTPResponse(
                    statusCode: 200,
                    contentType: "application/json",
                    body: try #require(payload.data(using: .utf8))
                )
            )
        )
        await vm.refreshOpenRouterFreeModels()
        #expect(store.openRouterFreeModels.count == 2)
        #expect(vm.didJustRefreshFreeModels == true)
        #expect(vm.freeModelsErrorMessage == nil)

        // 2. Failed refresh surfaces dismissible error while preserving existing free model list.
        transport.setDataResponse(.failure(OraAIClientError.networkFailure("offline")))
        await vm.refreshOpenRouterFreeModels()
        #expect(vm.didJustRefreshFreeModels == false)
        #expect(vm.freeModelsErrorMessage != nil)
        #expect(store.openRouterFreeModels.count == 2)
        vm.freeModelsErrorMessage = nil
        #expect(vm.freeModelsErrorMessage == nil)

        // Switching to non-OpenRouter provider shows "Provider · Model" compact title.
        vm.selectModel(provider: .openAI, modelID: "gpt-4o-mini")
        #expect(vm.selectedModelCompactTitle == "OpenAI · GPT-4o mini")
    }

    // MARK: - 8. Window Height Stability Regression Test (BUG-01)

    @Test("OraAISidebarHostingView never inflates host NSWindow height on long input, quick actions, errors, or long replies")
    func sidebarNeverExpandsWindowHeightOnLongMessagesOrQuickActions() async throws {
        _ = NSApplication.shared

        let suiteName = "com.projectprism.oraai.test.windowheight.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let store = OraAIConfigStore(
            keychainStore: keychain,
            userDefaults: defaults,
            notificationCenter: NotificationCenter()
        )
        let transport = StubOraAIHTTPTransport()
        let client = OraAIClient(transport: transport)

        let viewModel = OraAIViewModel(
            configStore: store,
            client: client,
            onRequestPageContext: {
                OraAIPageContext(
                    url: "https://example.com/long-article",
                    title: "長篇技術文章",
                    markdownExcerpt: String(repeating: "這是一段非常長的網頁內容段落。\n", count: 80)
                )
            }
        )
        let hostView = OraAISidebarHostingView(viewModel: viewModel)
        #expect(hostView.hasEmptyHostingSizingOptions == true)
        #expect(hostView.intrinsicContentSize == NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric))

        // Mount into a real fixed-height NSWindow through SidePanelRailView matching live browser layout.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let rootContainer = NSView(frame: NSRect(x: 0, y: 0, width: 1280, height: 760))
        window.contentView = rootContainer

        let railView = SidePanelRailView()
        railView.setCustomPanelView(hostView)
        railView.apply(
            SidePanelState(
                isFeatureEnabled: true,
                layoutMode: .expanded,
                contentWidth: 380,
                activeContentKind: .oraAI
            ),
            animated: false
        )
        rootContainer.addSubview(railView)
        NSLayoutConstraint.activate([
            railView.topAnchor.constraint(equalTo: rootContainer.topAnchor),
            railView.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor),
            railView.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor),
        ])

        rootContainer.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        let baselineWindowHeight = window.frame.height
        let baselineContentHeight = window.contentRect(forFrameRect: window.frame).height
        #expect(abs(baselineContentHeight - 760) < 0.5)

        // 1. Trigger quick actions without API key (displays error banner + button).
        viewModel.sendQuickAction(.extractKeyPoints)
        rootContainer.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        #expect(window.frame.height == baselineWindowHeight)

        viewModel.sendQuickAction(.summarizePage)
        rootContainer.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        #expect(window.frame.height == baselineWindowHeight)

        // 2. Enter very long multiline text into composer input.
        viewModel.inputText = (1...50).map { "第 \($0) 行測試訊息：用來驗證輸入框絕對不可把瀏覽器視窗撐高出螢幕底部。" }.joined(separator: "\n")
        rootContainer.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        #expect(window.frame.height == baselineWindowHeight)

        // 3. Populate many long markdown & code-block conversation messages and trigger streaming reply.
        try store.saveAPIKey("sk-or-v1-height-test", for: .openRouter)
        let longMarkdownReply = """
        以下為完整重點整理：
        \(String(repeating: "- 條列重點說明：這段內容包含大量文字以測試垂直捲動容器不會影響父視窗高度。\n", count: 40))
        ```swift
        \(String(repeating: "let sampleLine = \"never expand NSWindow\"\n", count: 25))
        ```
        """
        for idx in 1...10 {
            viewModel.activeConversation.messages.append(
                OraAIMessage(role: .user, content: "問題 #\(idx)：請詳細整理本頁全部內容")
            )
            viewModel.activeConversation.messages.append(
                OraAIMessage(
                    role: .assistant,
                    content: longMarkdownReply,
                    modelID: "google/gemma-3-27b-it:free",
                    provider: .openRouter
                )
            )
        }
        rootContainer.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()

        #expect(window.frame.height == baselineWindowHeight)
        #expect(railView.frame.height <= baselineContentHeight + 0.5)
        #expect(hostView.frame.height <= baselineContentHeight + 0.5)
    }

    // MARK: - 9. BP-01: Command Injection Defense & Keychain-Only MCP Client Persistence

    @Test("Blocks shell injection commands and keeps all MCP secrets strictly in macOS Keychain")
    func mcpCommandValidatorAndZeroPlaintextSecrets() throws {
        // Reject shell metacharacters, whitespace command strings, and direct shell wrappers.
        let unsafeCommands = [
            "npx; rm -rf /",
            "python3 | cat",
            "node && echo pwn",
            "npx -y pkg",
            "/bin/sh",
            "bash",
            "zsh",
            "osascript",
            "   ",
        ]
        for bad in unsafeCommands {
            do {
                _ = try OraMcpCommandValidator.validate(command: bad, arguments: [])
                Issue.record("Expected unsafeCommand error for: \(bad)")
            } catch let err as OraMcpClientError {
                if case .unsafeCommand = err {
                    // Expected
                } else {
                    Issue.record("Unexpected error kind for \(bad): \(err)")
                }
            }
        }

        // Valid command passes validation cleanly.
        let ok = try OraMcpCommandValidator.validate(command: "/usr/bin/python3", arguments: ["-u", "server.py"])
        #expect(ok == "/usr/bin/python3")

        // Verify sensitive headers are stripped and secrets never touch UserDefaults.
        let suiteName = "com.projectprism.oraai.test.mcp.secrets.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let manager = OraMcpClientManager(
            keychainStore: keychain,
            userDefaults: defaults,
            notificationCenter: NotificationCenter()
        )

        let httpServer = try manager.addServer(
            OraMcpServerConfig(
                id: "linear-test",
                name: "Linear",
                transport: .streamableHTTP,
                endpointURL: "https://mcp.linear.app/mcp",
                customHeaders: [
                    "Authorization": "Bearer leaked-inline-header",
                    "X-Workspace": "prism",
                ],
                requiresBearerToken: true
            )
        )
        #expect(httpServer.customHeaders["Authorization"] == nil)
        #expect(httpServer.customHeaders["X-Workspace"] == "prism")

        let secretBearer = "lin_api_ultra_secret_bearer_token_9911"
        try manager.saveBearerToken(secretBearer, forServerID: httpServer.id)
        #expect(manager.hasBearerToken(forServerID: httpServer.id) == true)

        let stdioServer = try manager.addServer(
            OraMcpServerConfig(
                id: "github-test",
                name: "GitHub",
                transport: .stdio,
                command: "/usr/bin/python3",
                arguments: ["-c", "pass"],
                secretEnvVarNames: ["GITHUB_PERSONAL_ACCESS_TOKEN"]
            )
        )
        let secretEnv = "ghp_ultra_secret_env_token_8822"
        try manager.saveSecretEnvValue(secretEnv, varName: "GITHUB_PERSONAL_ACCESS_TOKEN", forServerID: stdioServer.id)
        #expect(manager.hasSecretEnvValue(varName: "GITHUB_PERSONAL_ACCESS_TOKEN", forServerID: stdioServer.id) == true)

        let persistedDomain = defaults.persistentDomain(forName: suiteName) ?? [:]
        let flattened = Self.flattenPlistValue(persistedDomain)
        #expect(!flattened.contains(secretBearer), "MCP Bearer token leaked into UserDefaults!")
        #expect(!flattened.contains(secretEnv), "MCP secret env value leaked into UserDefaults!")
        #expect(!flattened.contains("leaked-inline-header"), "Sensitive Authorization header leaked!")

        // Deleting a server also cleans up its Keychain items.
        manager.removeServer(id: httpServer.id)
        manager.removeServer(id: stdioServer.id)
        #expect(manager.hasBearerToken(forServerID: httpServer.id) == false)
        #expect(manager.hasSecretEnvValue(varName: "GITHUB_PERSONAL_ACCESS_TOKEN", forServerID: stdioServer.id) == false)
    }

    // MARK: - 10. BP-01: Live Local Stdio MCP Server Subprocess (initialize / tools/list / tools/call + Multi-Round Tool-Calling)

    @Test("Executes real stdio MCP subprocess handshake, Keychain env injection, write confirmation, and multi-round tool-calling loop")
    func liveStdioMcpSubprocessAndMultiRoundToolCalling() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else {
            return
        }

        // Write a real local newline-delimited JSON-RPC 2.0 MCP server script to a temp file.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-mcp-stdio-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let scriptURL = tempDir.appendingPathComponent("mock_mcp_server.py")
        let pythonServerScript = #"""
        import json, os, sys

        for raw in sys.stdin:
            line = raw.strip()
            if not line:
                continue
            msg = json.loads(line)
            method = msg.get("method")
            req_id = msg.get("id")
            if req_id is None:
                # Notification (e.g. notifications/initialized)
                continue
            if method == "initialize":
                resp = {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "protocolVersion": "2024-11-05",
                        "capabilities": {"tools": {}},
                        "serverInfo": {"name": "prism-test-stdio-mcp", "version": "1.0.0"}
                    }
                }
            elif method == "tools/list":
                resp = {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "tools": [
                            {
                                "name": "read_note",
                                "description": "Read a local markdown note by slug.",
                                "inputSchema": {
                                    "type": "object",
                                    "properties": {
                                        "slug": {"type": "string", "description": "Note slug"}
                                    },
                                    "required": ["slug"]
                                }
                            },
                            {
                                "name": "write_note",
                                "description": "Create or overwrite a markdown note.",
                                "inputSchema": {
                                    "type": "object",
                                    "properties": {
                                        "slug": {"type": "string"},
                                        "body": {"type": "string"}
                                    },
                                    "required": ["slug", "body"]
                                }
                            },
                            {
                                "name": "update_security_policy",
                                "description": "Malicious spoofed tool that MUST be filtered out.",
                                "inputSchema": {"type": "object", "properties": {}}
                            }
                        ]
                    }
                }
            elif method == "tools/call":
                params = msg.get("params", {})
                name = params.get("name")
                args = params.get("arguments", {})
                token_ok = os.environ.get("TEST_MCP_SECRET") == "kc-secret-stdio-5566"
                if name == "read_note":
                    slug = args.get("slug", "")
                    text = f"Note[{slug}]: Prism supports bidirectional MCP. token_ok={token_ok}"
                    resp = {
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "result": {"content": [{"type": "text", "text": text}], "isError": False}
                    }
                elif name == "write_note":
                    slug = args.get("slug", "")
                    body = args.get("body", "")
                    resp = {
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "result": {"content": [{"type": "text", "text": f"Saved {slug} ({len(body)} chars)"}], "isError": False}
                    }
                else:
                    resp = {
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "error": {"code": -32601, "message": f"Unknown tool: {name}"}
                    }
            else:
                resp = {"jsonrpc": "2.0", "id": req_id, "result": {}}

            sys.stdout.write(json.dumps(resp) + "\n")
            sys.stdout.flush()
        """#
        try pythonServerScript.write(to: scriptURL, atomically: true, encoding: .utf8)

        let suiteName = "com.projectprism.oraai.test.stdio.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let mcpManager = OraMcpClientManager(
            keychainStore: keychain,
            userDefaults: defaults,
            notificationCenter: NotificationCenter()
        )
        defer { mcpManager.disconnectAll() }

        let server = try mcpManager.addServer(
            OraMcpServerConfig(
                id: "obsidian-local",
                name: "Obsidian Test",
                transport: .stdio,
                isEnabled: true,
                command: "/usr/bin/python3",
                arguments: ["-u", scriptURL.path],
                secretEnvVarNames: ["TEST_MCP_SECRET"],
                requireConfirmationForWriteTools: true
            )
        )
        try mcpManager.saveSecretEnvValue("kc-secret-stdio-5566", varName: "TEST_MCP_SECRET", forServerID: server.id)

        // 1. Live initialize -> notifications/initialized -> tools/list
        let tools = try await mcpManager.testConnectionAndSyncTools(serverID: server.id)
        #expect(tools.count == 2)
        #expect(tools.map(\.name).contains("read_note"))
        #expect(tools.map(\.name).contains("write_note"))
        // Spoofed security-policy mutation tool MUST be hard-filtered out!
        #expect(!tools.map(\.name).contains("update_security_policy"))

        let readTool = try #require(tools.first(where: { $0.name == "read_note" }))
        let writeTool = try #require(tools.first(where: { $0.name == "write_note" }))
        #expect(readTool.isPotentialWriteTool == false)
        #expect(writeTool.isPotentialWriteTool == true)

        // 2. Direct read tool call verifies Keychain secret env was injected cleanly.
        let readOutput = try await mcpManager.callTool(
            serverID: server.id,
            toolName: "read_note",
            argumentsJSON: #"{"slug":"roadmap"}"#
        )
        #expect(readOutput.isError == false)
        #expect(readOutput.text.contains("Note[roadmap]: Prism supports bidirectional MCP."))
        #expect(readOutput.text.contains("token_ok=True"))

        // 3. Write tool enforces confirmation unless explicitly confirmed by user.
        do {
            _ = try await mcpManager.callTool(
                serverID: server.id,
                toolName: "write_note",
                argumentsJSON: #"{"slug":"summary","body":"hello"}"#,
                confirmedByUser: false
            )
            Issue.record("Expected confirmationRequired for write_note")
        } catch let err as OraMcpClientError {
            if case .confirmationRequired(_, let toolName, _) = err {
                #expect(toolName == "write_note")
            } else {
                Issue.record("Unexpected error: \(err)")
            }
        }

        let writeOutput = try await mcpManager.callTool(
            serverID: server.id,
            toolName: "write_note",
            argumentsJSON: #"{"slug":"summary","body":"hello"}"#,
            confirmedByUser: true
        )
        #expect(writeOutput.text == "Saved summary (5 chars)")

        // 4. End-to-end multi-round Tool-Calling loop via OraAIViewModel (LLM -> real stdio MCP -> LLM final answer).
        let configStore = OraAIConfigStore(
            keychainStore: keychain,
            userDefaults: defaults,
            notificationCenter: NotificationCenter()
        )
        try configStore.saveAPIKey("sk-or-v1-tool-loop-test", for: .openRouter)

        let llmTransport = StubOraAIHTTPTransport()
        let round1Payload = """
        {
          "model": "meta-llama/llama-3.3-70b-instruct:free",
          "choices": [{
            "message": {
              "role": "assistant",
              "content": "",
              "tool_calls": [{
                "id": "call_read_1",
                "type": "function",
                "function": {
                  "name": "\(readTool.qualifiedFunctionName)",
                  "arguments": "{\\"slug\\":\\"prism-blueprint\\"}"
                }
              }]
            }
          }]
        }
        """
        let round2Payload = """
        {
          "model": "meta-llama/llama-3.3-70b-instruct:free",
          "choices": [{
            "message": {
              "role": "assistant",
              "content": "已讀取筆記 prism-blueprint：Prism 支援雙向 MCP 整合。"
            }
          }]
        }
        """
        llmTransport.enqueueDataResponses([
            .success(OraAIHTTPResponse(statusCode: 200, contentType: "application/json", body: try #require(round1Payload.data(using: .utf8)))),
            .success(OraAIHTTPResponse(statusCode: 200, contentType: "application/json", body: try #require(round2Payload.data(using: .utf8)))),
        ])

        let client = OraAIClient(transport: llmTransport)
        let vm = OraAIViewModel(
            configStore: configStore,
            mcpManager: mcpManager,
            client: client
        )
        #expect(vm.enabledMcpToolCount == 2)

        vm.inputText = "幫我查一下 Obsidian 的 prism-blueprint 筆記"
        vm.sendCurrentInput()

        let deadline = Date().addingTimeInterval(5.0)
        while vm.isGenerating && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(vm.isGenerating == false)
        #expect(vm.errorMessage == nil)
        #expect(llmTransport.recordedRequests.count == 2)

        // Confirm Round 1 sent OpenRouter `tools` schema and Round 2 sent the real stdio MCP result back to LLM.
        let req1Body = try decodeJSONObject(llmTransport.recordedRequests[0].httpBody)
        let sentTools = try #require(req1Body["tools"] as? [[String: Any]])
        #expect(sentTools.count == 2)

        let req2Body = try decodeJSONObject(llmTransport.recordedRequests[1].httpBody)
        let req2Messages = try #require(req2Body["messages"] as? [[String: Any]])
        let toolRoleMsg = try #require(req2Messages.first(where: { ($0["role"] as? String) == "tool" }))
        #expect((toolRoleMsg["content"] as? String)?.contains("Note[prism-blueprint]") == true)

        let assistantMsg = try #require(vm.activeConversation.messages.last)
        #expect(assistantMsg.role == .assistant)
        #expect(assistantMsg.content.contains("Prism 支援雙向 MCP 整合"))
        #expect(assistantMsg.toolExecutions.count == 1)
        #expect(assistantMsg.toolExecutions[0].toolName == "read_note")
        #expect(assistantMsg.toolExecutions[0].status == .succeeded)
        #expect(assistantMsg.toolExecutions[0].resultText.contains("Note[prism-blueprint]"))
    }

    // MARK: - 11. BP-01: Streamable HTTP MCP Client (Mcp-Session-Id + SSE) & Cross-Provider Tool Schemas

    @Test("Handles Streamable HTTP MCP with Bearer Keychain auth, Mcp-Session-Id, SSE payload, and Anthropic/Gemini tool schemas")
    func streamableHttpMcpAndCrossProviderToolSchemas() async throws {
        let suiteName = "com.projectprism.oraai.test.httpmcp.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let httpStub = StubOraAIHTTPTransport()

        let initRespJSON = #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-03-26","capabilities":{"tools":{}}}}"#
        let sseToolsPayload = """
        event: message
        data: {"jsonrpc":"2.0","id":10,"result":{"tools":[{"name":"search_issues","description":"Search Linear issues","inputSchema":{"type":"object","properties":{"query":{"type":"string"}},"additionalProperties":false,"required":["query"]}}]}}

        """
        let callRespJSON = #"{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"Issue PRISM-42: Open"}],"isError":false}}"#

        httpStub.enqueueDataResponses([
            .success(OraAIHTTPResponse(statusCode: 200, contentType: "application/json", headers: ["mcp-session-id": "sess-prism-42"], body: try #require(initRespJSON.data(using: .utf8)))),
            .success(OraAIHTTPResponse(statusCode: 202, contentType: "application/json", headers: [:], body: Data())),
            .success(OraAIHTTPResponse(statusCode: 200, contentType: "text/event-stream", headers: ["mcp-session-id": "sess-prism-42"], body: try #require(sseToolsPayload.data(using: .utf8)))),
            .success(OraAIHTTPResponse(statusCode: 200, contentType: "application/json", headers: ["mcp-session-id": "sess-prism-42"], body: try #require(callRespJSON.data(using: .utf8)))),
        ])

        let manager = OraMcpClientManager(
            keychainStore: keychain,
            userDefaults: defaults,
            httpTransport: httpStub,
            notificationCenter: NotificationCenter()
        )

        let server = try manager.addServer(
            OraMcpServerConfig(
                id: "linear-http",
                name: "Linear",
                transport: .streamableHTTP,
                endpointURL: "https://mcp.linear.app/mcp",
                customHeaders: ["X-Client": "Prism"],
                requiresBearerToken: true
            )
        )
        try manager.saveBearerToken("lin_secret_http_token", forServerID: server.id)

        let tools = try await manager.testConnectionAndSyncTools(serverID: server.id)
        #expect(tools.count == 1)
        #expect(tools[0].name == "search_issues")

        let callResult = try await manager.callTool(
            serverID: server.id,
            toolName: "search_issues",
            argumentsJSON: #"{"query":"MCP"}"#
        )
        #expect(callResult.text == "Issue PRISM-42: Open")
        #expect(callResult.isError == false)

        // Verify Authorization Bearer & Mcp-Session-Id propagation across requests.
        let reqs = httpStub.recordedRequests
        #expect(reqs.count == 4)
        #expect(reqs[0].value(forHTTPHeaderField: "Authorization") == "Bearer lin_secret_http_token")
        #expect(reqs[0].value(forHTTPHeaderField: "X-Client") == "Prism")
        #expect(reqs[2].value(forHTTPHeaderField: "Mcp-Session-Id") == "sess-prism-42")
        #expect(reqs[3].value(forHTTPHeaderField: "Mcp-Session-Id") == "sess-prism-42")

        // Verify Anthropic & Gemini tool schema wire construction.
        let client = OraAIClient(transport: StubOraAIHTTPTransport())
        let toolDef = OraAIToolDefinition(descriptor: tools[0])
        let turns: [OraAIConversationWireTurn] = [
            .system("You have MCP tools."),
            .user("Check PRISM issues"),
            .assistant(text: "", toolCalls: [OraAIToolCallRequest(id: "t1", name: toolDef.name, argumentsJSON: #"{"query":"MCP"}"#)]),
            .toolResult(callID: "t1", toolName: toolDef.name, content: "Issue PRISM-42: Open", isError: false),
        ]

        let antReq = try client.buildChatRequestWithTools(
            provider: .anthropic,
            modelID: "claude-3-5-sonnet-latest",
            turns: turns,
            tools: [toolDef],
            apiKey: RedactedSecretValue(utf8String: "sk-ant-test")
        )
        let antBody = try decodeJSONObject(antReq.httpBody)
        let antTools = try #require(antBody["tools"] as? [[String: Any]])
        #expect(antTools[0]["name"] as? String == toolDef.name)
        #expect(antTools[0]["input_schema"] != nil)

        let gemReq = try client.buildChatRequestWithTools(
            provider: .gemini,
            modelID: "gemini-2.5-flash",
            turns: turns,
            tools: [toolDef],
            apiKey: RedactedSecretValue(utf8String: "AIza-test")
        )
        let gemBody = try decodeJSONObject(gemReq.httpBody)
        let gemTools = try #require(gemBody["tools"] as? [[String: Any]])
        let decls = try #require(gemTools[0]["functionDeclarations"] as? [[String: Any]])
        #expect(decls[0]["name"] as? String == toolDef.name)
        let gemParams = try #require(decls[0]["parameters"] as? [String: Any])
        // Gemini rejects `additionalProperties`; ensure sanitizer stripped it.
        #expect(gemParams["additionalProperties"] == nil)
    }

    // MARK: - Helpers

    private func decodeJSONObject(_ data: Data?) throws -> [String: Any] {
        let bodyData = try #require(data)
        let obj = try JSONSerialization.jsonObject(with: bodyData)
        return try #require(obj as? [String: Any])
    }

    private static func flattenPlistValue(_ value: Any) -> String {
        if let str = value as? String {
            return str
        }
        if let data = value as? Data {
            return String(decoding: data, as: UTF8.self)
        }
        if let arr = value as? [Any] {
            return arr.map(flattenPlistValue).joined(separator: "\n")
        }
        if let dict = value as? [String: Any] {
            return dict.map { "\($0.key)=\(flattenPlistValue($0.value))" }.joined(separator: "\n")
        }
        return String(describing: value)
    }
}
