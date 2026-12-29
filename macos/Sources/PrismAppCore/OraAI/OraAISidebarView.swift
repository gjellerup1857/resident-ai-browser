import AppKit
import Combine
import Foundation
import PrismCoreService
import PrismSecurity
import SwiftUI

// ============================================================================
// Project Prism for macOS — Ora AI Sidebar View, ViewModel & AppKit Hosting
// ============================================================================
// Pure native SwiftUI + AppKit sidebar assistant (Brave Leo equivalent).
// - Zero mock responses: dispatches real HTTPS/SSE requests through `OraAIClient`.
// - Strictly reads API keys from macOS Keychain via `OraAIConfigStore`.
// - Respects `OraAIZeroAIDomainGuard` + `PrismCoreService.getSecurityPolicy()`.
// - Uses native `NSTextView` with `hasMarkedText()` guard so CJK IME composition
//   Enter confirmation NEVER prematurely submits a message.

/// ViewModel driving `OraAISidebarView` and `OraAISidebarHostingView`.
@MainActor
public final class OraAIViewModel: ObservableObject {
    public let configStore: OraAIConfigStore
    public let mcpManager: OraMcpClientManager
    public let client: OraAIClient
    private let coreService: PrismCoreService?
    private let zeroAIGuard: OraAIZeroAIDomainGuard

    /// Callback invoked when the user enables page-context attachment and submits a prompt.
    public var onRequestPageContext: (@MainActor () async -> OraAIPageContext?)?
    /// Callback invoked when the user clicks "前往設定" (e.g. missing API key or gear icon).
    public var onOpenSettings: (@MainActor (OraAIProvider?) -> Void)?
    /// Callback invoked when the user clicks "啟用瀏覽器操控 (MCP)" directly inside Ora AI's MCP popover.
    public var onRequestEnableBrowserMcp: (@MainActor () async -> Bool)?

    @Published public var activeConversation: OraAIConversation
    @Published public var inputText: String = ""
    @Published public var includePageContext: Bool
    @Published public var isGenerating: Bool = false
    @Published public var isRefreshingFreeModels: Bool = false
    @Published public var isHistoryPopoverPresented: Bool = false
    @Published public var isMcpPopoverPresented: Bool = false
    @Published public var isSyncingMcpTools: Bool = false
    @Published public var isEnablingBrowserMcp: Bool = false
    @Published public var disabledMcpServerIDsForSession: Set<String> = []
    @Published public var pendingToolConfirmation: OraMcpPendingToolConfirmation?
    @Published public var errorMessage: String?
    @Published public var missingKeyProvider: OraAIProvider?
    @Published public var currentPageTitle: String?
    @Published public var isCurrentPageZeroAIBlocked: Bool = false
    @Published public var freeModelsErrorMessage: String?
    @Published public var didJustRefreshFreeModels: Bool = false

    private var generationTask: Task<Void, Never>?
    private var refreshIndicatorResetTask: Task<Void, Never>?
    private var configCancellable: AnyCancellable?
    private var mcpCancellable: AnyCancellable?
    private var pendingConfirmationContinuation: CheckedContinuation<Bool, Never>?
    private var maxHistoryMessagesInRequest: Int = 20

    public init(
        configStore: OraAIConfigStore = .shared,
        mcpManager: OraMcpClientManager = .shared,
        client: OraAIClient = OraAIClient(),
        coreService: PrismCoreService? = nil,
        zeroAIGuard: OraAIZeroAIDomainGuard = OraAIZeroAIDomainGuard(),
        onRequestPageContext: (@MainActor () async -> OraAIPageContext?)? = nil,
        onOpenSettings: (@MainActor (OraAIProvider?) -> Void)? = nil,
        onRequestEnableBrowserMcp: (@MainActor () async -> Bool)? = nil
    ) {
        self.configStore = configStore
        self.mcpManager = mcpManager
        self.client = client
        self.coreService = coreService
        self.zeroAIGuard = zeroAIGuard
        self.onRequestPageContext = onRequestPageContext
        self.onOpenSettings = onOpenSettings
        self.onRequestEnableBrowserMcp = onRequestEnableBrowserMcp
        self.includePageContext = configStore.settings.includePageContextByDefault

        if let latest = configStore.conversations.first {
            self.activeConversation = latest
        } else {
            self.activeConversation = OraAIConversation(
                provider: configStore.settings.selectedProvider,
                modelID: configStore.settings.effectiveModelID
            )
        }

        self.configCancellable = configStore.objectWillChange.sink { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.objectWillChange.send()
                await self.refreshPageContextStatus()
            }
        }
        self.mcpCancellable = mcpManager.objectWillChange.sink { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                self?.objectWillChange.send()
            }
        }
    }

    // MARK: - Derived Properties

    public var hasPageContextCapability: Bool {
        onRequestPageContext != nil
    }

    public var selectedProvider: OraAIProvider {
        configStore.settings.selectedProvider
    }

    public var effectiveModelID: String {
        configStore.settings.effectiveModelID
    }

    public var selectedModelDisplayName: String {
        let modelID = effectiveModelID
        if let known = configStore.availableModels(for: selectedProvider).first(where: { $0.id == modelID }) {
            return known.displayName
        }
        return modelID
    }

    /// Compact model label shown inside the sidebar top model capsule.
    public var selectedModelCompactTitle: String {
        let full = selectedModelDisplayName
        let compact = full
            .replacingOccurrences(of: " Instruct ", with: " ")
            .replacingOccurrences(of: " Instruct", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if selectedProvider == .openRouter {
            return compact
        }
        return "\(selectedProvider.displayName) · \(compact)"
    }

    public var conversations: [OraAIConversation] {
        configStore.conversations
    }

    // MARK: - External MCP Client Tools for Current Session

    public var activeMcpTools: [OraMcpToolDescriptor] {
        mcpManager.activeTools(excludingServerIDs: disabledMcpServerIDsForSession)
    }

    public var enabledMcpToolCount: Int {
        activeMcpTools.count
    }

    public var enabledMcpServerCount: Int {
        mcpManager.servers.filter { $0.isEnabled && !disabledMcpServerIDsForSession.contains($0.id) }.count
    }

    public func isMcpServerActiveInSession(_ serverID: String) -> Bool {
        guard let server = mcpManager.servers.first(where: { $0.id == serverID }), server.isEnabled else {
            return false
        }
        return !disabledMcpServerIDsForSession.contains(serverID)
    }

    public func toggleMcpServerForSession(_ serverID: String) {
        if disabledMcpServerIDsForSession.contains(serverID) {
            disabledMcpServerIDsForSession.remove(serverID)
        } else {
            disabledMcpServerIDsForSession.insert(serverID)
        }
    }

    public func syncEnabledMcpServers() async {
        guard !isSyncingMcpTools else { return }
        isSyncingMcpTools = true
        defer { isSyncingMcpTools = false }

        let targets = mcpManager.servers.filter {
            $0.isEnabled && !disabledMcpServerIDsForSession.contains($0.id)
        }
        for server in targets {
            _ = try? await mcpManager.testConnectionAndSyncTools(serverID: server.id)
        }
    }

    /// Resolves a pending high-risk MCP write-tool confirmation prompt from the UI.
    public func resolvePendingToolConfirmation(approved: Bool) {
        pendingToolConfirmation = nil
        if let continuation = pendingConfirmationContinuation {
            pendingConfirmationContinuation = nil
            continuation.resume(returning: approved)
        }
    }

    // MARK: - Model Selection & Catalog Refresh

    public func selectModel(provider: OraAIProvider, modelID: String) {
        configStore.setSelectedModel(provider: provider, modelID: modelID)
        activeConversation.provider = provider
        activeConversation.modelID = modelID
        missingKeyProvider = nil
        errorMessage = nil
    }

    public func refreshKeyStatuses() {
        configStore.refreshKeychainStatuses()
        if let missing = missingKeyProvider, configStore.isProviderReady(missing) {
            missingKeyProvider = nil
            errorMessage = nil
        }
    }

    /// Fetches live `:free` models from OpenRouter `/api/v1/models`.
    /// On success, flashes a transient refresh checkmark without leaving a persistent banner.
    /// On failure, retains cached/built-in free models and surfaces a dismissible error message.
    public func refreshOpenRouterFreeModels() async {
        guard !isRefreshingFreeModels else { return }
        isRefreshingFreeModels = true
        freeModelsErrorMessage = nil
        didJustRefreshFreeModels = false
        refreshIndicatorResetTask?.cancel()
        defer { isRefreshingFreeModels = false }

        let apiKey = try? configStore.loadAPIKey(for: .openRouter)
        do {
            let models = try await client.fetchOpenRouterFreeModels(apiKey: apiKey)
            if !models.isEmpty {
                configStore.updateOpenRouterFreeModels(models)
            }
            freeModelsErrorMessage = nil
            didJustRefreshFreeModels = true
            refreshIndicatorResetTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                self?.didJustRefreshFreeModels = false
            }
        } catch {
            didJustRefreshFreeModels = false
            freeModelsErrorMessage = "無法更新免費模型，已保留目前清單（\(configStore.openRouterFreeModels.count) 個）。"
        }
    }

    /// Refreshes active tab title & Zero-AI protection status for the compact sidebar bar.
    public func refreshPageContextStatus() async {
        guard let provider = onRequestPageContext else {
            currentPageTitle = nil
            isCurrentPageZeroAIBlocked = false
            return
        }
        guard let context = await provider() else {
            currentPageTitle = nil
            isCurrentPageZeroAIBlocked = false
            return
        }
        let policy = coreService?.getSecurityPolicy() ?? .safeDefault
        let blocked = configStore.settings.respectZeroAIDomains && zeroAIGuard.isBlocked(url: context.url, policy: policy)
        isCurrentPageZeroAIBlocked = blocked
        let trimmedTitle = context.title.trimmingCharacters(in: .whitespacesAndNewlines)
        currentPageTitle = trimmedTitle.isEmpty ? context.url : trimmedTitle
    }

    // MARK: - Session Management

    public func startNewConversation() {
        cancelGeneration()
        activeConversation = OraAIConversation(
            provider: selectedProvider,
            modelID: effectiveModelID
        )
        errorMessage = nil
        missingKeyProvider = nil
        isHistoryPopoverPresented = false
    }

    public func selectConversation(_ conversation: OraAIConversation) {
        cancelGeneration()
        activeConversation = conversation
        errorMessage = nil
        missingKeyProvider = nil
        isHistoryPopoverPresented = false
    }

    public func deleteConversation(_ conversation: OraAIConversation) {
        configStore.deleteConversation(id: conversation.id)
        if activeConversation.id == conversation.id {
            if let next = configStore.conversations.first {
                activeConversation = next
            } else {
                activeConversation = OraAIConversation(
                    provider: selectedProvider,
                    modelID: effectiveModelID
                )
            }
        }
    }

    public func clearAllConversations() {
        cancelGeneration()
        configStore.clearAllConversations()
        activeConversation = OraAIConversation(
            provider: selectedProvider,
            modelID: effectiveModelID
        )
        errorMessage = nil
        missingKeyProvider = nil
    }

    public func openSettings(for provider: OraAIProvider? = nil) {
        onOpenSettings?(provider ?? selectedProvider)
    }

    // MARK: - Messaging & Streaming Generation

    public func sendCurrentInput() {
        let prompt = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isGenerating else { return }
        inputText = ""
        dispatchPrompt(prompt, requiresPageContext: false)
    }

    public func sendQuickAction(_ action: OraAIQuickAction) {
        guard !isGenerating else { return }
        includePageContext = true
        dispatchPrompt(action.promptText, requiresPageContext: true)
    }

    /// Aborts any active generation immediately (also wired for hardware `Esc` takeover).
    public func cancelGeneration() {
        resolvePendingToolConfirmation(approved: false)
        generationTask?.cancel()
        generationTask = nil
        if isGenerating {
            isGenerating = false
            persistActiveConversationIfNonEmpty()
        }
    }

    private func dispatchPrompt(_ userPrompt: String, requiresPageContext: Bool) {
        errorMessage = nil
        missingKeyProvider = nil

        let provider = selectedProvider
        let modelID = effectiveModelID
        let settings = configStore.settings

        // 1. Validate API key presence from Keychain before sending.
        let apiKey: RedactedSecretValue?
        do {
            apiKey = try configStore.loadAPIKey(for: provider)
        } catch {
            errorMessage = "讀取 macOS Keychain 金鑰失敗：\(error.localizedDescription)"
            return
        }

        if provider.requiresAPIKey {
            let hasValidKey = apiKey.map { !$0.exposeUTF8String().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
            if !hasValidKey {
                missingKeyProvider = provider
                errorMessage = OraAIClientError.missingAPIKey(provider: provider).localizedDescription
                return
            }
        }

        isGenerating = true
        let baseURL = configStore.baseURL(for: provider)
        let currentPolicy = coreService?.getSecurityPolicy() ?? .safeDefault

        generationTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isGenerating = false
                self.generationTask = nil
            }

            // 2. Resolve optional page context while strictly enforcing Zero-AI domain protection.
            var resolvedPageContext: OraAIPageContext?
            if self.includePageContext, let fetchContext = self.onRequestPageContext {
                if let candidate = await fetchContext() {
                    let isBlocked = self.configStore.settings.respectZeroAIDomains && self.zeroAIGuard.isBlocked(url: candidate.url, policy: currentPolicy)
                    self.isCurrentPageZeroAIBlocked = isBlocked
                    let trimmedTitle = candidate.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.currentPageTitle = trimmedTitle.isEmpty ? candidate.url : trimmedTitle

                    if isBlocked {
                        if requiresPageContext {
                            self.errorMessage = "目前頁面受 Zero-AI 敏感網域保護，已禁止讀取或傳送內容至 AI。"
                            return
                        }
                        resolvedPageContext = nil
                    } else {
                        resolvedPageContext = candidate
                    }
                }
            }

            // 3. Append user message & placeholder assistant message.
            let attachedTitle = resolvedPageContext.map { ctx -> String in
                let trimmed = ctx.title.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? ctx.url : trimmed
            }
            let userMessage = OraAIMessage(
                role: .user,
                content: userPrompt,
                attachedPageTitle: attachedTitle
            )
            let assistantMessageID = UUID()
            let assistantPlaceholder = OraAIMessage(
                id: assistantMessageID,
                role: .assistant,
                content: "",
                modelID: modelID,
                provider: provider
            )

            if self.activeConversation.messages.isEmpty {
                self.activeConversation.title = Self.deriveConversationTitle(from: userPrompt)
            }
            self.activeConversation.provider = provider
            self.activeConversation.modelID = modelID
            self.activeConversation.updatedAt = Date()
            self.activeConversation.messages.append(userMessage)

            // Build wire messages before appending the empty assistant placeholder.
            let wireMessages = self.buildWireMessages(
                systemPrompt: settings.systemPrompt,
                pageContext: resolvedPageContext
            )

            self.activeConversation.messages.append(assistantPlaceholder)
            self.persistActiveConversationIfNonEmpty()

            // 4. Dispatch real multi-round MCP tool-calling loop when external or built-in Prism MCP tools are active,
            //    otherwise stream directly via SSE / NDJSON for lowest TTFT.
            do {
                if self.mcpManager === OraMcpClientManager.shared {
                    _ = self.mcpManager.syncBuiltInFromRunningLocalServerIfAvailable()
                }
                if self.enabledMcpServerCount > 0 {
                    await self.mcpManager.syncEnabledServersIfNeeded(
                        excludingServerIDs: self.disabledMcpServerIDsForSession
                    )
                }

                let activeTools = self.activeMcpTools
                if !activeTools.isEmpty {
                    let toolDefs = activeTools.map(OraAIToolDefinition.init(descriptor:))
                    let response = try await self.client.runToolCallingLoop(
                        provider: provider,
                        modelID: modelID,
                        messages: wireMessages,
                        tools: toolDefs,
                        temperature: settings.temperature,
                        maxTokens: nil,
                        maxRounds: OraAIClient.maxToolCallingRounds,
                        apiKey: apiKey,
                        baseURLOverride: baseURL,
                        zdrEnforced: false
                    ) { [weak self] toolCall in
                        guard let self else {
                            throw OraAIClientError.cancelled
                        }
                        return try await self.executeMcpToolCall(
                            toolCall,
                            assistantMessageID: assistantMessageID
                        )
                    }

                    self.setAssistantFinalContent(
                        messageID: assistantMessageID,
                        text: response.content,
                        reportedModelID: response.modelID
                    )
                    if response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && !self.assistantMessageHasToolExecutions(messageID: assistantMessageID) {
                        self.removeEmptyAssistantMessage(messageID: assistantMessageID)
                        self.errorMessage = "模型未回傳文字內容，請重試或切換其他模型。"
                    }
                } else {
                    let stream = self.client.streamMessage(
                        provider: provider,
                        modelID: modelID,
                        messages: wireMessages,
                        temperature: settings.temperature,
                        maxTokens: nil,
                        apiKey: apiKey,
                        baseURLOverride: baseURL,
                        zdrEnforced: false
                    )

                    var receivedContent = false
                    for try await delta in stream {
                        try Task.checkCancellation()
                        if !delta.text.isEmpty {
                            receivedContent = true
                            self.appendAssistantDelta(
                                messageID: assistantMessageID,
                                text: delta.text,
                                reportedModelID: delta.modelID
                            )
                        } else if let reportedModel = delta.modelID, !reportedModel.isEmpty {
                            self.updateAssistantModelID(messageID: assistantMessageID, modelID: reportedModel)
                        }
                    }

                    if !receivedContent {
                        self.removeEmptyAssistantMessage(messageID: assistantMessageID)
                        self.errorMessage = "模型未回傳文字內容，請重試或切換其他模型。"
                    }
                }
            } catch is CancellationError {
                self.finalizeCancelledAssistantMessage(messageID: assistantMessageID)
            } catch OraAIClientError.cancelled {
                self.finalizeCancelledAssistantMessage(messageID: assistantMessageID)
            } catch let clientError as OraAIClientError {
                self.removeEmptyAssistantMessage(messageID: assistantMessageID)
                if case .missingAPIKey(let missing) = clientError {
                    self.missingKeyProvider = missing
                }
                self.errorMessage = clientError.localizedDescription
            } catch {
                self.removeEmptyAssistantMessage(messageID: assistantMessageID)
                self.errorMessage = error.localizedDescription
            }

            self.activeConversation.updatedAt = Date()
            self.persistActiveConversationIfNonEmpty()
        }
    }

    private func executeMcpToolCall(
        _ call: OraAIToolCallRequest,
        assistantMessageID: UUID
    ) async throws -> OraAIToolExecutionOutcome {
        try Task.checkCancellation()
        let argsSummary = OraMcpClientManager.summarizeArguments(call.argumentsJSON)

        guard let resolved = mcpManager.resolveTool(
            qualifiedFunctionName: call.name,
            excludingServerIDs: disabledMcpServerIDsForSession
        ) else {
            let record = OraAIToolExecutionRecord(
                callID: call.id,
                serverID: "unknown",
                serverName: "MCP",
                toolName: call.name,
                argumentsSummary: argsSummary,
                status: .failed,
                resultText: "找不到對應的已啟用 MCP 工具：\(call.name)",
                isError: true
            )
            upsertToolExecution(record, in: assistantMessageID)
            return OraAIToolExecutionOutcome(content: record.resultText, isError: true)
        }

        let server = resolved.server
        let tool = resolved.tool
        var record = OraAIToolExecutionRecord(
            callID: call.id,
            serverID: server.id,
            serverName: server.name,
            toolName: tool.name,
            argumentsSummary: argsSummary,
            status: .running,
            isPotentialWriteTool: tool.isPotentialWriteTool
        )

        var userConfirmed = false
        if tool.isPotentialWriteTool && server.requireConfirmationForWriteTools {
            record.status = .awaitingConfirmation
            upsertToolExecution(record, in: assistantMessageID)

            let approved = await requestUserToolConfirmation(
                OraMcpPendingToolConfirmation(
                    serverID: server.id,
                    serverName: server.name,
                    toolName: tool.name,
                    argumentsSummary: argsSummary
                )
            )
            try Task.checkCancellation()

            if !approved {
                record.status = .rejected
                record.isError = true
                record.resultText = "使用者已拒絕執行此寫入操作。"
                upsertToolExecution(record, in: assistantMessageID)
                return OraAIToolExecutionOutcome(content: record.resultText, isError: true)
            }
            userConfirmed = true
        }

        record.status = .running
        upsertToolExecution(record, in: assistantMessageID)

        do {
            let output = try await mcpManager.callTool(
                serverID: server.id,
                toolName: tool.name,
                argumentsJSON: call.argumentsJSON,
                confirmedByUser: userConfirmed
            )
            record.status = output.isError ? .failed : .succeeded
            record.isError = output.isError
            record.resultText = output.text
            record.durationMs = output.durationMs
            upsertToolExecution(record, in: assistantMessageID)
            return OraAIToolExecutionOutcome(content: output.text, isError: output.isError)
        } catch OraMcpClientError.cancelled {
            throw OraAIClientError.cancelled
        } catch is CancellationError {
            throw OraAIClientError.cancelled
        } catch {
            record.status = .failed
            record.isError = true
            record.resultText = error.localizedDescription
            upsertToolExecution(record, in: assistantMessageID)
            return OraAIToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    private func requestUserToolConfirmation(_ request: OraMcpPendingToolConfirmation) async -> Bool {
        resolvePendingToolConfirmation(approved: false)
        pendingToolConfirmation = request
        return await withCheckedContinuation { continuation in
            pendingConfirmationContinuation = continuation
        }
    }

    private func upsertToolExecution(_ record: OraAIToolExecutionRecord, in messageID: UUID) {
        guard let msgIdx = activeConversation.messages.firstIndex(where: { $0.id == messageID }) else {
            return
        }
        if let existingIdx = activeConversation.messages[msgIdx].toolExecutions.firstIndex(where: { $0.id == record.id }) {
            activeConversation.messages[msgIdx].toolExecutions[existingIdx] = record
        } else {
            activeConversation.messages[msgIdx].toolExecutions.append(record)
        }
    }

    private func setAssistantFinalContent(messageID: UUID, text: String, reportedModelID: String?) {
        guard let idx = activeConversation.messages.firstIndex(where: { $0.id == messageID }) else {
            return
        }
        activeConversation.messages[idx].content = text
        if let reportedModelID, !reportedModelID.isEmpty {
            activeConversation.messages[idx].modelID = reportedModelID
        }
    }

    private func assistantMessageHasToolExecutions(messageID: UUID) -> Bool {
        guard let idx = activeConversation.messages.firstIndex(where: { $0.id == messageID }) else {
            return false
        }
        return !activeConversation.messages[idx].toolExecutions.isEmpty
    }

    private func buildWireMessages(
        systemPrompt: String,
        pageContext: OraAIPageContext?
    ) -> [OraAIMessage] {
        var result: [OraAIMessage] = []
        var systemSections: [String] = []

        let trimmedSystem = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSystem.isEmpty {
            systemSections.append(trimmedSystem)
        }
        if let pageContext {
            systemSections.append(pageContext.formattedPromptBlock())
        }
        if !systemSections.isEmpty {
            result.append(OraAIMessage(role: .system, content: systemSections.joined(separator: "\n\n")))
        }

        let recentHistory = activeConversation.messages
            .filter { !$0.isError && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .suffix(maxHistoryMessagesInRequest)
        result.append(contentsOf: recentHistory)
        return result
    }

    private func appendAssistantDelta(messageID: UUID, text: String, reportedModelID: String?) {
        guard let idx = activeConversation.messages.firstIndex(where: { $0.id == messageID }) else {
            return
        }
        activeConversation.messages[idx].content += text
        if let reportedModelID, !reportedModelID.isEmpty {
            activeConversation.messages[idx].modelID = reportedModelID
        }
    }

    private func updateAssistantModelID(messageID: UUID, modelID: String) {
        guard let idx = activeConversation.messages.firstIndex(where: { $0.id == messageID }) else {
            return
        }
        activeConversation.messages[idx].modelID = modelID
    }

    private func removeEmptyAssistantMessage(messageID: UUID) {
        if let idx = activeConversation.messages.firstIndex(where: { $0.id == messageID }),
           activeConversation.messages[idx].content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           activeConversation.messages[idx].toolExecutions.isEmpty {
            activeConversation.messages.remove(at: idx)
        }
    }

    private func finalizeCancelledAssistantMessage(messageID: UUID) {
        removeEmptyAssistantMessage(messageID: messageID)
    }

    private func persistActiveConversationIfNonEmpty() {
        guard !activeConversation.messages.isEmpty else { return }
        configStore.upsertConversation(activeConversation)
    }

    private static func deriveConversationTitle(from prompt: String) -> String {
        let singleLine = prompt
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if singleLine.count <= 26 {
            return singleLine
        }
        return String(singleLine.prefix(26)) + "…"
    }
}

// MARK: - Ora AI Sidebar SwiftUI View

/// Pure native SwiftUI sidebar panel (Brave Leo AI equivalent) for Project Prism.
@MainActor
public struct OraAISidebarView: View {
    @ObservedObject private var viewModel: OraAIViewModel
    private let topBannerView: AnyView?
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var modelMenuPresenter = OraAINativeMenuPresenter()
    @State private var isModelButtonHovered = false
    @State private var copiedMessageID: UUID?

    public init(viewModel: OraAIViewModel, topBannerView: AnyView? = nil) {
        self.viewModel = viewModel
        self.topBannerView = topBannerView
    }

    private var theme: OraAITheme {
        OraAITheme(colorScheme: colorScheme)
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar

            Rectangle()
                .fill(theme.hairlineBorder)
                .frame(height: 1)

            if let freeError = viewModel.freeModelsErrorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.orange)
                    Text(freeError)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.secondaryText)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button {
                        viewModel.freeModelsErrorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(theme.secondaryText)
                    }
                    .buttonStyle(.plain)
                    .help("關閉提示")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(theme.subtleSurface)

                Rectangle()
                    .fill(theme.hairlineBorder)
                    .frame(height: 1)
            }

            conversationArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)

            if let pending = viewModel.pendingToolConfirmation {
                toolConfirmationBanner(pending)
            }

            if let errorMessage = viewModel.errorMessage {
                errorBanner(message: errorMessage)
            }

            Rectangle()
                .fill(theme.hairlineBorder)
                .frame(height: 1)

            composerArea
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.sidebarBackground)
        .clipped()
        .onAppear {
            viewModel.refreshKeyStatuses()
            Task {
                await viewModel.refreshPageContextStatus()
            }
        }
    }

    // MARK: - Top Header Bar

    private var headerBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.accent)

                    Text("Ora AI")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.primaryText)
                }

                Spacer(minLength: 4)

                // External MCP Client tools capsule (quick per-session server toggles)
                mcpToolsCapsuleButton

                // Toggle attaching current page context (clean line-art document icon)
                if viewModel.hasPageContextCapability {
                    pageContextHeaderButton
                }

                // Conversation history switcher
                Button {
                    viewModel.isHistoryPopoverPresented.toggle()
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.secondaryText)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("對話紀錄")
                .popover(isPresented: $viewModel.isHistoryPopoverPresented, arrowEdge: .bottom) {
                    conversationHistoryPopover
                }

                // New conversation
                Button {
                    viewModel.startNewConversation()
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.secondaryText)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("新對話")

                // Open Ora AI Settings
                Button {
                    viewModel.openSettings()
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.secondaryText)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Ora AI 設定")
            }

            // Compact model picker + refresh free models button
            HStack(spacing: 6) {
                modelPickerMenu

                Button {
                    Task {
                        await viewModel.refreshOpenRouterFreeModels()
                    }
                } label: {
                    Group {
                        if viewModel.isRefreshingFreeModels {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.75)
                        } else if viewModel.didJustRefreshFreeModels {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Color(red: 0.30, green: 0.82, blue: 0.48))
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(theme.secondaryText)
                        }
                    }
                    .frame(width: 30, height: 30)
                    .background(theme.dropdownBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(theme.controlBorder, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(viewModel.isRefreshingFreeModels)
                .help("重新整理 OpenRouter 免費模型清單")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(theme.headerBackground)
    }

    private var modelPickerMenu: some View {
        Button {
            modelMenuPresenter.popUp(items: buildModelPickerMenuItems(), minimumWidth: 250)
        } label: {
            HStack(spacing: 6) {
                if viewModel.selectedProvider == .openRouter {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(theme.accent)
                }

                Text(viewModel.selectedModelCompactTitle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                Image(systemName: "chevron.down")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(theme.secondaryText)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity)
            .frame(height: 30)
            .background(theme.dropdownBackground)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        isModelButtonHovered ? theme.outlineButtonBorder : theme.controlBorder,
                        lineWidth: 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .background(OraAINativeMenuAnchorRepresentable(presenter: modelMenuPresenter))
        .accessibilityLabel(viewModel.selectedModelCompactTitle)
        .onHover { hovering in
            isModelButtonHovered = hovering
        }
    }

    private func buildModelPickerMenuItems() -> [OraAINativeMenuItem] {
        var items: [OraAINativeMenuItem] = []

        items.append(.sectionHeader("OpenRouter 免費模型（\(viewModel.configStore.openRouterFreeModels.count)）"))
        for model in viewModel.configStore.openRouterFreeModels {
            let isSelected = viewModel.selectedProvider == .openRouter && viewModel.effectiveModelID == model.id
            let suffix = model.formattedContextLength.map { " · \($0)" } ?? ""
            items.append(
                .action(
                    title: "\(model.displayName)\(suffix)",
                    isSelected: isSelected
                ) {
                    viewModel.selectModel(provider: .openRouter, modelID: model.id)
                }
            )
        }

        items.append(.separator)
        items.append(
            .action(title: "重新整理 OpenRouter 免費模型") {
                Task { @MainActor in
                    await viewModel.refreshOpenRouterFreeModels()
                }
            }
        )

        let configuredOtherProviders = OraAIProvider.allCases.filter {
            $0 != .openRouter && viewModel.configStore.isProviderReady($0)
        }
        if !configuredOtherProviders.isEmpty {
            items.append(.separator)
            items.append(.sectionHeader("已設定之平台模型"))
            for provider in configuredOtherProviders {
                let subItems: [OraAINativeMenuItem] = viewModel.configStore.availableModels(for: provider).map { model in
                    let isSelected = viewModel.selectedProvider == provider && viewModel.effectiveModelID == model.id
                    return .action(title: model.displayName, isSelected: isSelected) {
                        viewModel.selectModel(provider: provider, modelID: model.id)
                    }
                }
                items.append(.submenu(title: provider.displayName, items: subItems))
            }
        }

        let unconfiguredProviders = OraAIProvider.allCases.filter {
            $0 != .openRouter && !viewModel.configStore.isProviderReady($0)
        }
        if !unconfiguredProviders.isEmpty {
            items.append(.separator)
            items.append(.sectionHeader("其他平台（需設定金鑰）"))
            for provider in unconfiguredProviders {
                var subItems: [OraAINativeMenuItem] = viewModel.configStore.availableModels(for: provider).map { model in
                    let isSelected = viewModel.selectedProvider == provider && viewModel.effectiveModelID == model.id
                    return .action(title: model.displayName, isSelected: isSelected) {
                        viewModel.selectModel(provider: provider, modelID: model.id)
                    }
                }
                subItems.append(.separator)
                subItems.append(
                    .action(title: "前往設定 \(provider.displayName) 金鑰…") {
                        viewModel.openSettings(for: provider)
                    }
                )
                items.append(.submenu(title: provider.displayName, items: subItems))
            }
        }

        return items
    }

    private var conversationHistoryPopover: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("對話紀錄")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.primaryText)
                Spacer()
                if !viewModel.conversations.isEmpty {
                    Button("全部清除") {
                        viewModel.clearAllConversations()
                        viewModel.isHistoryPopoverPresented = false
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.red.opacity(0.85))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            if viewModel.conversations.isEmpty {
                Text("尚無對話紀錄")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 20)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(viewModel.conversations) { conv in
                            HStack(spacing: 8) {
                                Button {
                                    viewModel.selectConversation(conv)
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(conv.title)
                                            .font(.system(size: 12.5, weight: conv.id == viewModel.activeConversation.id ? .semibold : .regular))
                                            .foregroundStyle(conv.id == viewModel.activeConversation.id ? theme.accent : theme.primaryText)
                                            .lineLimit(1)
                                        Text("\(conv.messages.count) 則訊息 · \(conv.provider.displayName)")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(theme.secondaryText)
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    viewModel.deleteConversation(conv)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11))
                                        .foregroundStyle(theme.secondaryText)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(conv.id == viewModel.activeConversation.id ? theme.accent.opacity(0.12) : Color.clear)
                            )
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 260)
            }
        }
        .frame(width: 260)
        .background(theme.cardBackground)
    }

    private var mcpToolsCapsuleButton: some View {
        let toolCount = viewModel.enabledMcpToolCount
        let serverCount = viewModel.enabledMcpServerCount
        let hasActive = toolCount > 0 || serverCount > 0

        return Button {
            viewModel.isMcpPopoverPresented.toggle()
        } label: {
            HStack(spacing: 4) {
                Circle()
                    .fill(hasActive ? Color(red: 0.30, green: 0.82, blue: 0.48) : theme.secondaryText.opacity(0.45))
                    .frame(width: 5.5, height: 5.5)

                Text(toolCount > 0 ? "MCP · \(toolCount)" : "MCP")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(hasActive ? theme.primaryText : theme.secondaryText)
            }
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(theme.dropdownBackground)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(hasActive ? theme.accent.opacity(0.45) : theme.controlBorder, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .help("外部 MCP 工具伺服器")
        .popover(isPresented: $viewModel.isMcpPopoverPresented, arrowEdge: .bottom) {
            mcpServersPopover
        }
    }

    private var mcpServersPopover: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("MCP 瀏覽器與外部工具")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.primaryText)
                Spacer()
                if viewModel.isSyncingMcpTools {
                    ProgressView()
                        .controlSize(.mini)
                } else if !viewModel.mcpManager.servers.isEmpty {
                    Button("同步工具") {
                        Task {
                            await viewModel.syncEnabledMcpServers()
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(theme.accent)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            // Built-in Prism Browser Control MCP quick status / one-click activation bar.
            HStack(spacing: 8) {
                Circle()
                    .fill(viewModel.mcpManager.isBuiltInPrismBrowserMcpConnected ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 1) {
                    Text(
                        viewModel.mcpManager.isBuiltInPrismBrowserMcpConnected
                            ? "Prism 瀏覽器操控已連線"
                            : "尚未啟用瀏覽器操控 (MCP)"
                    )
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(theme.primaryText)
                    if let remote = viewModel.mcpManager.builtInRemotePublicEndpoint, !remote.isEmpty {
                        Text("已與遠端 MCP 同步：\(remote)")
                            .font(.system(size: 10))
                            .foregroundStyle(theme.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else if viewModel.mcpManager.isBuiltInPrismBrowserMcpConnected {
                        Text("Ora AI 可直接透過 MCP 讀寫與操作分頁")
                            .font(.system(size: 10))
                            .foregroundStyle(theme.secondaryText)
                    } else {
                        Text("啟用後 Ora AI 即可直接操縱瀏覽器分頁")
                            .font(.system(size: 10))
                            .foregroundStyle(theme.secondaryText)
                    }
                }
                Spacer(minLength: 4)
                if !viewModel.mcpManager.isBuiltInPrismBrowserMcpConnected,
                   let enableAction = viewModel.onRequestEnableBrowserMcp
                {
                    Button {
                        viewModel.isEnablingBrowserMcp = true
                        Task {
                            _ = await enableAction()
                            await viewModel.syncEnabledMcpServers()
                            viewModel.isEnablingBrowserMcp = false
                        }
                    } label: {
                        if viewModel.isEnablingBrowserMcp {
                            ProgressView().controlSize(.mini)
                        } else {
                            Text("啟用")
                                .font(.system(size: 11, weight: .semibold))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .disabled(viewModel.isEnablingBrowserMcp)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(theme.subtleSurface.opacity(0.65))

            Divider()

            if viewModel.mcpManager.servers.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("尚未掛載外部 MCP 伺服器")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.primaryText)
                    Text("可於設定頁掛載 Notion、Obsidian、GitHub、Linear 或本機檔案系統。")
                        .font(.system(size: 11))
                        .foregroundStyle(theme.secondaryText)
                }
                .padding(12)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(viewModel.mcpManager.servers) { server in
                            let isSessionActive = viewModel.isMcpServerActiveInSession(server.id)
                            HStack(spacing: 8) {
                                Toggle(
                                    "",
                                    isOn: Binding(
                                        get: { isSessionActive },
                                        set: { _ in
                                            if !server.isEnabled {
                                                viewModel.mcpManager.setServerEnabled(id: server.id, enabled: true)
                                            }
                                            viewModel.toggleMcpServerForSession(server.id)
                                        }
                                    )
                                )
                                .labelsHidden()
                                .toggleStyle(.checkbox)

                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 5) {
                                        Text(server.name)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(theme.primaryText)
                                            .lineLimit(1)
                                        Text(server.transport.shortBadge)
                                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                            .foregroundStyle(theme.secondaryText)
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(theme.subtleSurface)
                                            .clipShape(RoundedRectangle(cornerRadius: 3))
                                    }
                                    Text("\(server.cachedTools.count) 個工具")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(theme.secondaryText)
                                }

                                Spacer(minLength: 4)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 220)
            }

            Divider()

            HStack {
                Spacer()
                Button("管理 MCP 伺服器…") {
                    viewModel.isMcpPopoverPresented = false
                    viewModel.openSettings()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.accent)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .frame(width: 272)
        .background(theme.cardBackground)
    }

    private func toolConfirmationBanner(_ pending: OraMcpPendingToolConfirmation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
                Text("確認執行外部 MCP 寫入工具")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.primaryText)
                Spacer()
            }

            Text("\(pending.serverName) · \(pending.toolName)")
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(theme.accent)
                .lineLimit(1)

            Text(pending.argumentsSummary)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(theme.secondaryText)
                .lineLimit(3)

            HStack(spacing: 8) {
                Button("拒絕") {
                    viewModel.resolvePendingToolConfirmation(approved: false)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(theme.primaryText)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(theme.controlBackground)
                .clipShape(Capsule())
                .overlay(Capsule().stroke(theme.controlBorder, lineWidth: 1))

                Button("允許執行") {
                    viewModel.resolvePendingToolConfirmation(approved: true)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(theme.isDark ? Color(red: 0.08, green: 0.08, blue: 0.10) : .white)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Capsule().fill(theme.accent))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.orange.opacity(0.11))
    }

    // MARK: - Header Page Context Toggle Icon

    private var pageContextHeaderButton: some View {
        Group {
            if viewModel.isCurrentPageZeroAIBlocked {
                Image(systemName: "lock.shield")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(Color.orange)
                    .frame(width: 26, height: 26)
                    .help("Zero-AI 敏感網域已保護")
            } else {
                Button {
                    viewModel.includePageContext.toggle()
                } label: {
                    ZStack {
                        if viewModel.includePageContext {
                            Image(systemName: "doc.text")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(theme.accent)
                        } else {
                            ZStack {
                                Image(systemName: "doc")
                                    .font(.system(size: 13, weight: .regular))
                                    .foregroundStyle(theme.secondaryText.opacity(0.75))
                                Rectangle()
                                    .fill(theme.secondaryText.opacity(0.85))
                                    .frame(width: 15, height: 1.25)
                                    .rotationEffect(.degrees(-45))
                            }
                        }
                    }
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(viewModel.includePageContext ? theme.accent.opacity(0.12) : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(
                                viewModel.includePageContext ? theme.accent.opacity(0.32) : Color.clear,
                                lineWidth: 1
                            )
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(pageContextTooltip)
                .accessibilityLabel(viewModel.includePageContext ? "已附帶目前網頁" : "未附帶目前網頁")
            }
        }
    }

    private var pageContextTooltip: String {
        if viewModel.includePageContext {
            if let title = viewModel.currentPageTitle, !title.isEmpty {
                return "已附帶目前網頁：\(title)（點擊取消）"
            }
            return "已附帶目前網頁（點擊取消）"
        }
        return "未附帶目前網頁（點擊啟用）"
    }

    // MARK: - Conversation Messages Area

    private var conversationArea: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: true) {
                if viewModel.activeConversation.messages.isEmpty {
                    emptyStateView
                } else {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(viewModel.activeConversation.messages) { message in
                            messageRow(message)
                                .id(message.id)
                        }
                        Color.clear
                            .frame(height: 1)
                            .id("ora-ai-bottom-anchor")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 14)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: viewModel.activeConversation.messages.count) { _, _ in
                withAnimation(.easeOut(duration: 0.15)) {
                    proxy.scrollTo("ora-ai-bottom-anchor", anchor: .bottom)
                }
            }
            .onChange(of: viewModel.activeConversation.messages.last?.content) { _, _ in
                proxy.scrollTo("ora-ai-bottom-anchor", anchor: .bottom)
            }
        }
    }

    private var emptyStateView: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !viewModel.configStore.isProviderReady(viewModel.selectedProvider) {
                HStack(spacing: 8) {
                    Image(systemName: "key")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.accent)
                    Text("尚未設定 \(viewModel.selectedProvider.displayName) 金鑰")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondaryText)
                    Spacer(minLength: 4)
                    Button("前往設定") {
                        viewModel.openSettings(for: viewModel.selectedProvider)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(theme.accent)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(theme.controlBackground)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(theme.controlBorder, lineWidth: 1)
                )
            }

            if viewModel.hasPageContextCapability && !viewModel.isCurrentPageZeroAIBlocked {
                VStack(alignment: .leading, spacing: 6) {
                    Text("目前網頁")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.secondaryText)

                    HStack(spacing: 6) {
                        ForEach(OraAIQuickAction.allCases) { action in
                            Button {
                                viewModel.sendQuickAction(action)
                            } label: {
                                Text(action.title)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(theme.primaryText)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(theme.controlBackground)
                                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .stroke(theme.controlBorder, lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                            .disabled(viewModel.isGenerating)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.top, 16)
    }

    @ViewBuilder
    private func messageRow(_ message: OraAIMessage) -> some View {
        if message.role == .user {
            HStack {
                Spacer(minLength: 28)
                VStack(alignment: .trailing, spacing: 4) {
                    if let pageTitle = message.attachedPageTitle {
                        HStack(spacing: 4) {
                            Image(systemName: "doc.text")
                                .font(.system(size: 10))
                            Text(pageTitle)
                                .font(.system(size: 10.5))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .foregroundStyle(theme.secondaryText)
                        .frame(maxWidth: 220, alignment: .trailing)
                    }

                    Text(message.content)
                        .font(.system(size: 13))
                        .foregroundStyle(theme.userBubbleText)
                        .textSelection(.enabled)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .background(theme.userBubbleBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        } else {
            let isStreamingThisMessage = viewModel.isGenerating
                && message.id == viewModel.activeConversation.messages.last?.id

            VStack(alignment: .leading, spacing: 6) {
                if !message.toolExecutions.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(message.toolExecutions) { record in
                            OraAIToolExecutionCardView(record: record, theme: theme)
                        }
                    }
                }

                if message.content.isEmpty && isStreamingThisMessage {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                        Text(message.toolExecutions.isEmpty ? "生成中…" : "整理工具結果中…")
                            .font(.system(size: 12))
                            .foregroundStyle(theme.secondaryText)
                    }
                    .padding(.vertical, 4)
                } else if !message.content.isEmpty {
                    OraAIMarkdownContentView(text: message.content, theme: theme)
                }

                if !message.content.isEmpty {
                    HStack(spacing: 8) {
                        Spacer(minLength: 4)

                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(message.content, forType: .string)
                            copiedMessageID = message.id
                            Task { @MainActor in
                                try? await Task.sleep(for: .seconds(1.5))
                                if copiedMessageID == message.id {
                                    copiedMessageID = nil
                                }
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: copiedMessageID == message.id ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 10.5))
                                Text(copiedMessageID == message.id ? "已複製" : "複製")
                                    .font(.system(size: 11))
                            }
                            .foregroundStyle(theme.secondaryText)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 2)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.assistantBubbleBackground)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(theme.hairlineBorder, lineWidth: 1)
            )
        }
    }

    // MARK: - Error Banner

    private func errorBanner(message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Color(red: 0.96, green: 0.42, blue: 0.42))
                    .padding(.top, 1)

                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(theme.primaryText)
                    .lineLimit(6)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 4)

                Button {
                    viewModel.errorMessage = nil
                    viewModel.missingKeyProvider = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.secondaryText)
                }
                .buttonStyle(.plain)
            }

            if let missingProvider = viewModel.missingKeyProvider {
                Button {
                    viewModel.openSettings(for: missingProvider)
                } label: {
                    Text("前往設定填入 \(missingProvider.displayName) 金鑰")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(theme.isDark ? Color(red: 0.08, green: 0.08, blue: 0.10) : .white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(theme.accent))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.red.opacity(0.11))
    }

    // MARK: - Bottom Composer (IME-Safe Multiline Input)

    private var composerArea: some View {
        VStack(spacing: 6) {
            if viewModel.isGenerating {
                HStack {
                    Spacer()
                    Button {
                        viewModel.cancelGeneration()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 10))
                            Text("停止生成")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(theme.primaryText)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(theme.controlBackground)
                        .clipShape(Capsule())
                        .overlay(
                            Capsule()
                                .stroke(theme.controlBorder, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
            }

            HStack(alignment: .bottom, spacing: 8) {
                ZStack(alignment: .topLeading) {
                    if viewModel.inputText.isEmpty {
                        Text("輸入訊息（Enter 送出，Shift+Enter 換行）")
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.secondaryText.opacity(0.75))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }

                    OraAIComposerTextView(
                        text: $viewModel.inputText,
                        isDark: theme.isDark,
                        onSubmit: {
                            viewModel.sendCurrentInput()
                        }
                    )
                    .frame(minHeight: 36, maxHeight: 112)
                }
                .fixedSize(horizontal: false, vertical: true)
                .background(theme.inputBackground)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(theme.controlBorder, lineWidth: 1)
                )

                Button {
                    if viewModel.isGenerating {
                        viewModel.cancelGeneration()
                    } else {
                        viewModel.sendCurrentInput()
                    }
                } label: {
                    Image(systemName: viewModel.isGenerating ? "stop.fill" : "arrow.up")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(theme.isDark ? Color(red: 0.08, green: 0.08, blue: 0.10) : .white)
                        .frame(width: 32, height: 32)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(canSendOrStop ? theme.accent : theme.accent.opacity(0.35))
                        )
                }
                .buttonStyle(.plain)
                .disabled(!canSendOrStop)
                .help(viewModel.isGenerating ? "停止生成" : "送出訊息")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(theme.headerBackground)
    }

    private var canSendOrStop: Bool {
        if viewModel.isGenerating {
            return true
        }
        return !viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

// MARK: - AppKit Hosting View for One-Line SidePanel / Window Integration

/// Unconstrained `NSHostingView` subclass that never reports an intrinsic content size to AppKit,
/// preventing SwiftUI content updates from pushing out enclosing `SidePanelRailView` or `NSWindow` bounds.
@MainActor
private final class OraAIUnconstrainedHostingView<Content: View>: NSHostingView<Content> {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }
}

/// Pure native AppKit `NSView` wrapper hosting `OraAISidebarView` so `SidePanelRailView`
/// or `BrowserWindowController` can embed Ora AI in a single line without ever resizing the host window.
@MainActor
public final class OraAISidebarHostingView: NSView {
    public let viewModel: OraAIViewModel
    private let hostingView: OraAIUnconstrainedHostingView<OraAISidebarView>

    /// Returns `true` when the embedded `NSHostingView` disables SwiftUI-driven window/AutoLayout sizing.
    public var hasEmptyHostingSizingOptions: Bool {
        if #available(macOS 13.0, *) {
            return hostingView.sizingOptions.isEmpty
        }
        return true
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    public init(viewModel: OraAIViewModel, topBannerView: AnyView? = nil) {
        self.viewModel = viewModel
        self.hostingView = OraAIUnconstrainedHostingView(
            rootView: OraAISidebarView(viewModel: viewModel, topBannerView: topBannerView)
        )
        super.init(frame: .zero)

        wantsLayer = true
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.init(1), for: .vertical)
        setContentHuggingPriority(.init(1), for: .horizontal)
        setContentCompressionResistancePriority(.init(1), for: .vertical)
        setContentCompressionResistancePriority(.init(1), for: .horizontal)

        if #available(macOS 13.0, *) {
            // CRITICAL: Prevent SwiftUI minSize/intrinsicContentSize from inflating `NSWindow.frame.height`.
            hostingView.sizingOptions = []
        }
        hostingView.wantsLayer = true
        hostingView.layer?.masksToBounds = true
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        hostingView.setContentHuggingPriority(.init(1), for: .vertical)
        hostingView.setContentHuggingPriority(.init(1), for: .horizontal)
        hostingView.setContentCompressionResistancePriority(.init(1), for: .vertical)
        hostingView.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        addSubview(hostingView)

        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    public convenience init(
        configStore: OraAIConfigStore = .shared,
        mcpManager: OraMcpClientManager = .shared,
        client: OraAIClient = OraAIClient(),
        coreService: PrismCoreService? = nil,
        topBannerView: AnyView? = nil,
        onRequestPageContext: (@MainActor () async -> OraAIPageContext?)? = nil,
        onOpenSettings: (@MainActor (OraAIProvider?) -> Void)? = nil,
        onRequestEnableBrowserMcp: (@MainActor () async -> Bool)? = nil
    ) {
        let vm = OraAIViewModel(
            configStore: configStore,
            mcpManager: mcpManager,
            client: client,
            coreService: coreService,
            onRequestPageContext: onRequestPageContext,
            onOpenSettings: onOpenSettings,
            onRequestEnableBrowserMcp: onRequestEnableBrowserMcp
        )
        self.init(viewModel: vm, topBannerView: topBannerView)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Factory method for one-line creation from AppKit controllers.
    public static func makeSidebarView(
        configStore: OraAIConfigStore = .shared,
        mcpManager: OraMcpClientManager = .shared,
        coreService: PrismCoreService? = nil,
        topBannerView: AnyView? = nil,
        onRequestPageContext: (@MainActor () async -> OraAIPageContext?)? = nil,
        onOpenSettings: (@MainActor (OraAIProvider?) -> Void)? = nil,
        onRequestEnableBrowserMcp: (@MainActor () async -> Bool)? = nil
    ) -> OraAISidebarHostingView {
        OraAISidebarHostingView(
            configStore: configStore,
            mcpManager: mcpManager,
            coreService: coreService,
            topBannerView: topBannerView,
            onRequestPageContext: onRequestPageContext,
            onOpenSettings: onOpenSettings,
            onRequestEnableBrowserMcp: onRequestEnableBrowserMcp
        )
    }

    /// Immediately cancels active generation (e.g., when hardware `Esc` abort triggers).
    public func cancelActiveGeneration() {
        viewModel.cancelGeneration()
    }

    /// Refreshes active tab Zero-AI / title status when the main browser tab navigates or switches.
    public func notifyActiveTabChanged() {
        Task { @MainActor [weak self] in
            await self?.viewModel.refreshPageContextStatus()
        }
    }
}

// MARK: - IME-Safe Native AppKit Multiline Input (`NSTextView`)

/// Native AppKit `NSTextView` wrapper that checks `hasMarkedText()` before intercepting Return,
/// guaranteeing Chinese / Japanese / Korean IME composition confirmation never prematurely submits,
/// and strictly bounds its reported vertical size to `[36, 112]` pt with internal vertical scrolling.
private struct OraAIComposerTextView: NSViewRepresentable {
    private static let minComposerHeight: CGFloat = 36
    private static let maxComposerHeight: CGFloat = 112

    @Binding var text: String
    let isDark: Bool
    let onSubmit: @MainActor () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.setContentHuggingPriority(.init(1), for: .vertical)
        scrollView.setContentHuggingPriority(.init(1), for: .horizontal)
        scrollView.setContentCompressionResistancePriority(.init(1), for: .vertical)
        scrollView.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let textView = OraAIInputNSTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.drawsBackground = false
        textView.font = NSFont.systemFont(ofSize: 13)
        textView.textContainerInset = NSSize(width: 4, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 240, height: CGFloat.greatestFiniteMagnitude)
        let coordinator = context.coordinator
        textView.onSubmit = { [weak coordinator] in
            coordinator?.handleSubmit()
        }
        applyColors(to: textView)

        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? OraAIInputNSTextView else { return }
        applyColors(to: textView)
        let coordinator = context.coordinator
        textView.onSubmit = { [weak coordinator] in
            coordinator?.handleSubmit()
        }
        // CRITICAL: Never overwrite `textView.string` while CJK IME composition (`hasMarkedText`) is active.
        if !textView.hasMarkedText(), textView.string != text {
            textView.string = text
        }
    }

    @available(macOS 13.0, *)
    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView scrollView: NSScrollView,
        context: Context
    ) -> CGSize? {
        let targetWidth = max(120, proposal.width ?? scrollView.bounds.width.nonZeroOr(240))
        guard let textView = scrollView.documentView as? NSTextView,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer
        else {
            return CGSize(width: targetWidth, height: Self.minComposerHeight)
        }

        let inset = textView.textContainerInset
        let containerWidth = max(40, targetWidth - inset.width * 2)
        if abs(textContainer.containerSize.width - containerWidth) > 0.5 {
            textContainer.containerSize = NSSize(width: containerWidth, height: CGFloat.greatestFiniteMagnitude)
        }
        layoutManager.ensureLayout(for: textContainer)
        let usedHeight = layoutManager.usedRect(for: textContainer).height + inset.height * 2
        let clampedHeight = min(max(ceil(usedHeight), Self.minComposerHeight), Self.maxComposerHeight)
        return CGSize(width: targetWidth, height: clampedHeight)
    }

    private func applyColors(to textView: NSTextView) {
        let primary = isDark
            ? NSColor(white: 0.93, alpha: 1.0)
            : NSColor(red: 0x1C / 255.0, green: 0x1E / 255.0, blue: 0x26 / 255.0, alpha: 1.0)
        textView.textColor = primary
        textView.insertionPointColor = primary
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: OraAIComposerTextView

        init(parent: OraAIComposerTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            if !textView.hasMarkedText() {
                parent.text = textView.string
            }
        }

        func handleSubmit() {
            parent.onSubmit()
        }
    }
}

/// Custom `NSTextView` subclass protecting IME composition from premature Return submission.
private final class OraAIInputNSTextView: NSTextView {
    var onSubmit: (@MainActor () -> Void)?

    override func keyDown(with event: NSEvent) {
        let isReturnKey = event.keyCode == 36 || event.keyCode == 76
        if isReturnKey && !hasMarkedText() {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags.isEmpty {
                onSubmit?()
                return
            }
            if flags == [.shift] {
                insertNewline(nil)
                return
            }
        }
        super.keyDown(with: event)
    }
}

// MARK: - Lightweight Markdown & Code Block Renderer

private enum OraAIMarkdownSegment: Identifiable {
    case prose(id: Int, content: String)
    case code(id: Int, language: String?, content: String)

    var id: Int {
        switch self {
        case .prose(let id, _), .code(let id, _, _):
            return id
        }
    }
}

private struct OraAIMarkdownContentView: View {
    let text: String
    let theme: OraAITheme

    var body: some View {
        let segments = Self.parseSegments(text)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(segments) { segment in
                switch segment {
                case .prose(_, let content):
                    proseText(content)
                case .code(_, let language, let code):
                    OraAICodeBlockView(language: language, code: code, theme: theme)
                }
            }
        }
    }

    @ViewBuilder
    private func proseText(_ raw: String) -> some View {
        if let attributed = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) {
            Text(attributed)
                .font(.system(size: 13))
                .foregroundStyle(theme.primaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(raw)
                .font(.system(size: 13))
                .foregroundStyle(theme.primaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private static func parseSegments(_ input: String) -> [OraAIMarkdownSegment] {
        let lines = input.components(separatedBy: "\n")
        var segments: [OraAIMarkdownSegment] = []
        var buffer: [String] = []
        var inCodeBlock = false
        var codeLanguage: String?
        var nextID = 0

        func flushProse() {
            let joined = buffer.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !joined.isEmpty {
                segments.append(.prose(id: nextID, content: joined))
                nextID += 1
            }
            buffer.removeAll()
        }

        func flushCode() {
            let joined = buffer.joined(separator: "\n")
            segments.append(.code(id: nextID, language: codeLanguage, content: joined))
            nextID += 1
            buffer.removeAll()
            codeLanguage = nil
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCodeBlock {
                    flushCode()
                    inCodeBlock = false
                } else {
                    flushProse()
                    inCodeBlock = true
                    let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    codeLanguage = lang.isEmpty ? nil : lang
                }
            } else {
                buffer.append(line)
            }
        }

        if inCodeBlock {
            flushCode()
        } else {
            flushProse()
        }

        return segments
    }
}

private struct OraAIToolExecutionCardView: View {
    let record: OraAIToolExecutionRecord
    let theme: OraAITheme
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    statusIcon

                    Text("\(record.serverName) · \(record.toolName)")
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.primaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 4)

                    if let ms = record.durationMs {
                        Text("\(ms)ms")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(theme.secondaryText)
                    }

                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(theme.secondaryText)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                Rectangle()
                    .fill(theme.hairlineBorder)
                    .frame(height: 1)

                VStack(alignment: .leading, spacing: 6) {
                    Text("參數：\(record.argumentsSummary)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(theme.secondaryText)
                        .textSelection(.enabled)

                    if !record.resultText.isEmpty {
                        ScrollView(.vertical, showsIndicators: true) {
                            Text(record.resultText)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(record.isError ? Color(red: 0.96, green: 0.42, blue: 0.42) : theme.primaryText)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 120)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
            }
        }
        .background(theme.subtleSurface)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(theme.hairlineBorder, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch record.status {
        case .running:
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.7)
                .frame(width: 12, height: 12)
        case .awaitingConfirmation:
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(.orange)
        case .succeeded:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Color(red: 0.30, green: 0.82, blue: 0.48))
        case .failed, .rejected:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Color(red: 0.96, green: 0.42, blue: 0.42))
        }
    }
}

private struct OraAICodeBlockView: View {
    let language: String?
    let code: String
    let theme: OraAITheme
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language ?? "code")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.secondaryText)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                } label: {
                    Text(copied ? "已複製" : "複製")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(theme.secondaryText)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(theme.codeHeaderBackground)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(theme.primaryText)
                    .textSelection(.enabled)
                    .padding(10)
            }
        }
        .background(theme.codeBodyBackground)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(theme.hairlineBorder, lineWidth: 1)
        )
    }
}

// MARK: - Shared Internal Palette Aligned with Brave Nala Design System

struct OraAITheme {
    let colorScheme: ColorScheme

    var isDark: Bool { colorScheme == .dark }

    var sidebarBackground: Color {
        isDark ? Self.hex(0x16171B) : Self.hex(0xF6F7F9)
    }

    var headerBackground: Color {
        isDark ? Self.hex(0x1B1C21) : Self.hex(0xFFFFFF)
    }

    var subtleSurface: Color {
        isDark ? Self.hex(0x141519) : Self.hex(0xEFEFF2)
    }

    var cardBackground: Color {
        isDark ? Self.hex(0x1C1D22) : Self.hex(0xFFFFFF)
    }

    var controlBackground: Color {
        isDark ? Self.hex(0x22242B) : Self.hex(0xFFFFFF)
    }

    var dropdownBackground: Color {
        isDark ? Self.hex(0x1B1C20) : Self.hex(0xFFFFFF)
    }

    var inputBackground: Color {
        isDark ? Self.hex(0x131418) : Self.hex(0xFFFFFF)
    }

    var codeHeaderBackground: Color {
        isDark ? Self.hex(0x20222A) : Self.hex(0xE9ECEF)
    }

    var codeBodyBackground: Color {
        isDark ? Self.hex(0x121318) : Self.hex(0xF8F9FA)
    }

    var assistantBubbleBackground: Color {
        isDark ? Self.hex(0x1D1E24) : Self.hex(0xFFFFFF)
    }

    var userBubbleBackground: Color {
        isDark ? Self.hex(0x2E3354) : Self.hex(0x4C54D2)
    }

    var userBubbleText: Color {
        .white
    }

    var accent: Color {
        isDark ? Self.hex(0x95A2FF) : Self.hex(0x4C54D2)
    }

    var hairlineBorder: Color {
        isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
    }

    var controlBorder: Color {
        isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.16)
    }

    var outlineButtonBorder: Color {
        isDark ? Color.white.opacity(0.24) : Color.black.opacity(0.22)
    }

    var hoverBackground: Color {
        isDark ? Color.white.opacity(0.05) : Color.black.opacity(0.04)
    }

    var toggleOffTrack: Color {
        isDark ? Self.hex(0x3E414C) : Self.hex(0xCED4DA)
    }

    var toggleOnKnob: Color {
        isDark ? Self.hex(0x1C1D22) : Color.white
    }

    var primaryText: Color {
        isDark ? Color.white.opacity(0.92) : Self.hex(0x1C1E26)
    }

    var secondaryText: Color {
        isDark ? Color.white.opacity(0.60) : Self.hex(0x5E6472)
    }

    static func hex(_ value: UInt32, alpha: Double = 1.0) -> Color {
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return Color(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

// MARK: - Shared Native AppKit NSMenu Dropdown Engine (100% Capsule Framing + Reliable PopUp)

enum OraAINativeMenuItem {
    case sectionHeader(String)
    case separator
    case action(
        title: String,
        isSelected: Bool = false,
        isEnabled: Bool = true,
        handler: @MainActor () -> Void
    )
    case submenu(title: String, items: [OraAINativeMenuItem])
}

@MainActor
private final class OraAINativeMenuActionTarget: NSObject {
    private let handler: @MainActor () -> Void

    init(handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init()
    }

    @objc func invoke(_ sender: NSMenuItem) {
        handler()
    }
}

private final class OraAIFlippedMenuAnchorNSView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class OraAINativeMenuPresenter: ObservableObject {
    weak var anchorView: NSView?

    func popUp(items: [OraAINativeMenuItem], minimumWidth: CGFloat = 210) {
        guard let anchorView else { return }

        var retainedTargets: [OraAINativeMenuActionTarget] = []
        let menu = Self.buildMenu(from: items, retainedTargets: &retainedTargets)
        menu.minimumWidth = max(anchorView.bounds.width, minimumWidth)

        let origin = NSPoint(x: 0, y: anchorView.bounds.height + 4)
        menu.popUp(positioning: nil, at: origin, in: anchorView)
        _ = retainedTargets.count
    }

    private static func buildMenu(
        from items: [OraAINativeMenuItem],
        retainedTargets: inout [OraAINativeMenuActionTarget]
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        for entry in items {
            switch entry {
            case .sectionHeader(let title):
                menu.addItem(NSMenuItem.sectionHeader(title: title))
            case .separator:
                menu.addItem(NSMenuItem.separator())
            case .action(let title, let isSelected, let isEnabled, let handler):
                let target = OraAINativeMenuActionTarget(handler: handler)
                retainedTargets.append(target)
                let item = NSMenuItem(
                    title: title,
                    action: #selector(OraAINativeMenuActionTarget.invoke(_:)),
                    keyEquivalent: ""
                )
                item.target = target
                item.state = isSelected ? .on : .off
                item.isEnabled = isEnabled
                menu.addItem(item)
            case .submenu(let title, let subItems):
                let parentItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                parentItem.isEnabled = true
                parentItem.submenu = buildMenu(from: subItems, retainedTargets: &retainedTargets)
                menu.addItem(parentItem)
            }
        }
        return menu
    }
}

struct OraAINativeMenuAnchorRepresentable: NSViewRepresentable {
    let presenter: OraAINativeMenuPresenter

    func makeNSView(context: Context) -> NSView {
        let view = OraAIFlippedMenuAnchorNSView(frame: .zero)
        presenter.anchorView = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        presenter.anchorView = nsView
    }
}

private extension CGFloat {
    func nonZeroOr(_ fallback: CGFloat) -> CGFloat {
        (isFinite && self > 0) ? self : fallback
    }
}
