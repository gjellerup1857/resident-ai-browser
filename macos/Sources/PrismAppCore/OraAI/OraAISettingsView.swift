import AppKit
import Foundation
import PrismSecurity
import SwiftUI

// ============================================================================
// Project Prism for macOS — Ora AI Settings View (Brave Leo Settings Parity)
// ============================================================================
// Designed to embed cleanly inside `SettingsView` under the "Ora AI" section.
// All API keys and OAuth tokens are persisted exclusively via `PrismKeychainStore`.

/// Pure native SwiftUI settings view for configuring Ora AI (embedded in `SettingsView`).
@MainActor
public struct OraAISettingsView: View {
    @ObservedObject private var configStore: OraAIConfigStore
    @ObservedObject private var mcpManager: OraMcpClientManager
    private let client: OraAIClient
    public var onOpenAIEnginesSettings: (() -> Void)?
    public var onOpenPrivacySecuritySettings: (() -> Void)?
    public var onConversationsCleared: (() -> Void)?
    public var isGlobalZeroAIEnabled: Bool
    public var isSecurityTestBypassActive: Bool
    public var onToggleZeroAIProtection: ((Bool) async -> Bool)?
    public var onRestoreAllSecurityDefenses: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme

    @State private var draftCustomModelID: String = ""
    @State private var draftSystemPrompt: String = ""
    @State private var draftOllamaEndpoint: String = ""
    @State private var draftCustomEndpoint: String = ""
    @State private var draftAPIKeys: [OraAIProvider: String] = [:]
    @State private var expandedKeyProvider: OraAIProvider?
    @State private var isRefreshingFreeModels: Bool = false
    @State private var errorBannerMessage: String?
    @State private var isConfirmingClearHistory: Bool = false
    @State private var savedIndicatorTag: String?

    // External MCP Client management UI state
    @State private var isMcpEditorPresented: Bool = false
    @State private var editingMcpServerID: String?
    @State private var mcpDraftName: String = ""
    @State private var mcpDraftTransport: OraMcpTransportKind = .stdio
    @State private var mcpDraftCommand: String = ""
    @State private var mcpDraftArgumentsText: String = ""
    @State private var mcpDraftWorkingDirectory: String = ""
    @State private var mcpDraftEnvPlaintextLines: String = ""
    @State private var mcpDraftSecretEnvVarName: String = ""
    @State private var mcpDraftSecretEnvValue: String = ""
    @State private var mcpDraftSecretEnvNames: [String] = []
    @State private var mcpDraftEndpointURL: String = ""
    @State private var mcpDraftCustomHeadersLines: String = ""
    @State private var mcpDraftBearerToken: String = ""
    @State private var mcpDraftRequireWriteConfirmation: Bool = true
    @State private var testingMcpServerIDs: Set<String> = []
    @State private var expandedMcpToolServerIDs: Set<String> = []
    @State private var mcpServerErrors: [String: String] = [:]

    @MainActor
    public init(
        configStore: OraAIConfigStore = .shared,
        mcpManager: OraMcpClientManager = .shared,
        client: OraAIClient = OraAIClient(),
        isGlobalZeroAIEnabled: Bool = true,
        isSecurityTestBypassActive: Bool = false,
        onOpenAIEnginesSettings: (() -> Void)? = nil,
        onOpenPrivacySecuritySettings: (() -> Void)? = nil,
        onConversationsCleared: (() -> Void)? = nil,
        onToggleZeroAIProtection: ((Bool) async -> Bool)? = nil,
        onRestoreAllSecurityDefenses: (() -> Void)? = nil
    ) {
        self.configStore = configStore
        self.mcpManager = mcpManager
        self.client = client
        self.isGlobalZeroAIEnabled = isGlobalZeroAIEnabled
        self.isSecurityTestBypassActive = isSecurityTestBypassActive
        self.onOpenAIEnginesSettings = onOpenAIEnginesSettings
        self.onOpenPrivacySecuritySettings = onOpenPrivacySecuritySettings
        self.onConversationsCleared = onConversationsCleared
        self.onToggleZeroAIProtection = onToggleZeroAIProtection
        self.onRestoreAllSecurityDefenses = onRestoreAllSecurityDefenses
    }

    private var theme: OraAITheme {
        OraAITheme(colorScheme: colorScheme)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if isSecurityTestBypassActive {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.orange)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("GUARD RELAXED — 安全測試模式生效中（雙 Zero-AI 已關閉）")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(theme.primaryText)
                        Text("已暫時解除高風險確認、跨源污點與遠端 MCP 攔截（保留 Esc 急停與本機稽核日誌）；重新開啟此開關或任一 Zero-AI 開關即可自動加回所有安全防線。")
                            .font(.system(size: 12))
                            .foregroundStyle(theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 8)

                    if let onRestoreAllSecurityDefenses {
                        OraAISettingsOutlineButton(
                            title: "立即恢復全部防線",
                            theme: theme,
                            action: onRestoreAllSecurityDefenses
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(Color.orange.opacity(0.11))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.orange.opacity(0.32), lineWidth: 1)
                )
            }

            if let error = errorBannerMessage {
                OraAISettingsErrorBanner(message: error, theme: theme) {
                    errorBannerMessage = nil
                }
            }

            defaultModelCard
            contextAndPrivacyCard
            providerKeysAndEndpointsCard
            externalMcpServersCard
            conversationDataCard
        }
        .onAppear {
            syncDraftsFromStore()
            configStore.refreshKeychainStatuses()
        }
    }

    // MARK: - Card 1: Default Provider & Model Selection (including OpenRouter `:free`)

    private var defaultModelCard: some View {
        OraAISettingsCard(theme: theme) {
            VStack(alignment: .leading, spacing: 0) {
                OraAISettingsRow(
                    title: "預設 AI 平台",
                    subtitle: "側邊欄 Ora AI 預設使用的服務",
                    theme: theme
                ) {
                    OraAISettingsDropdown(
                        selectionTitle: configStore.settings.selectedProvider.displayName,
                        theme: theme,
                        itemsProvider: {
                            OraAIProvider.allCases.map { provider in
                                .action(
                                    title: provider.displayName,
                                    isSelected: provider == configStore.settings.selectedProvider
                                ) {
                                    configStore.setSelectedProvider(provider, resetModelToDefault: true)
                                    errorBannerMessage = nil
                                }
                            }
                        }
                    )
                }

                OraAISettingsDivider(theme: theme)

                // Dedicated OpenRouter Free Models picker + live refresh
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text("OpenRouter 免費模型")
                                    .font(.system(size: 14, weight: .regular))
                                    .foregroundStyle(theme.primaryText)

                                Text("\(configStore.openRouterFreeModels.count) 個可用")
                                    .font(.system(size: 11, weight: .semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(theme.accent.opacity(0.16))
                                    .foregroundStyle(theme.accent)
                                    .clipShape(Capsule())
                            }

                            Text(openRouterModelsSubtitle)
                                .font(.system(size: 12.5))
                                .foregroundStyle(theme.secondaryText)
                        }

                        Spacer(minLength: 8)

                        OraAISettingsOutlineButton(
                            title: isRefreshingFreeModels
                                ? "更新中…"
                                : (savedIndicatorTag == "freeModels" ? "已更新" : "重新整理"),
                            isDisabled: isRefreshingFreeModels,
                            theme: theme
                        ) {
                            Task {
                                await refreshOpenRouterFreeModels()
                            }
                        }
                    }

                    HStack(spacing: 10) {
                        OraAISettingsDropdown(
                            selectionTitle: selectedOpenRouterFreeModelTitle,
                            width: 320,
                            theme: theme,
                            itemsProvider: {
                                configStore.openRouterFreeModels.map { model in
                                    let isSelected = configStore.settings.selectedProvider == .openRouter
                                        && configStore.settings.selectedModelID == model.id
                                    let ctx = model.formattedContextLength.map { " (\($0))" } ?? ""
                                    return .action(
                                        title: "\(model.displayName)\(ctx)",
                                        isSelected: isSelected
                                    ) {
                                        configStore.setSelectedModel(provider: .openRouter, modelID: model.id)
                                        draftCustomModelID = ""
                                        errorBannerMessage = nil
                                    }
                                }
                            }
                        )

                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)

                if configStore.settings.selectedProvider != .openRouter {
                    OraAISettingsDivider(theme: theme)

                    OraAISettingsRow(
                        title: "\(configStore.settings.selectedProvider.displayName) 預設模型",
                        theme: theme
                    ) {
                        let provider = configStore.settings.selectedProvider
                        let models = configStore.availableModels(for: provider)
                        let currentLabel = models.first(where: { $0.id == configStore.settings.selectedModelID })?.displayName
                            ?? configStore.settings.selectedModelID

                        OraAISettingsDropdown(
                            selectionTitle: currentLabel,
                            theme: theme,
                            itemsProvider: {
                                models.map { model in
                                    .action(
                                        title: model.displayName,
                                        isSelected: configStore.settings.selectedModelID == model.id
                                    ) {
                                        configStore.setSelectedModel(provider: provider, modelID: model.id)
                                        draftCustomModelID = ""
                                        errorBannerMessage = nil
                                    }
                                }
                            }
                        )
                    }
                }

                OraAISettingsDivider(theme: theme)

                // Custom Model ID override
                VStack(alignment: .leading, spacing: 8) {
                    Text("自訂模型 ID（選填）")
                        .font(.system(size: 14, weight: .regular))
                        .foregroundStyle(theme.primaryText)
                    Text("留空時使用上方選定模型")
                        .font(.system(size: 12.5))
                        .foregroundStyle(theme.secondaryText)

                    HStack(spacing: 10) {
                        OraAISettingsTextField(
                            placeholder: configStore.settings.selectedModelID,
                            text: $draftCustomModelID,
                            theme: theme
                        )

                        OraAISettingsOutlineButton(
                            title: savedIndicatorTag == "customModel" ? "已套用" : "套用",
                            theme: theme
                        ) {
                            configStore.setCustomModelID(draftCustomModelID)
                            draftCustomModelID = configStore.settings.customModelID
                            errorBannerMessage = nil
                            flashSavedIndicator("customModel")
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)

                OraAISettingsDivider(theme: theme)

                // Temperature slider
                OraAISettingsRow(
                    title: "回覆溫度（Temperature）",
                    subtitle: "範圍 0.0 – 2.0",
                    theme: theme
                ) {
                    HStack(spacing: 10) {
                        Slider(
                            value: Binding(
                                get: { configStore.settings.temperature },
                                set: { configStore.setTemperature($0) }
                            ),
                            in: OraAISettingsSnapshot.minTemperature...OraAISettingsSnapshot.maxTemperature,
                            step: 0.1
                        )
                        .frame(width: 140)
                        .tint(theme.accent)

                        Text(String(format: "%.1f", configStore.settings.temperature))
                            .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(theme.primaryText)
                            .frame(width: 30, alignment: .trailing)
                    }
                }
            }
        }
    }

    // MARK: - Card 2: Page Context & Zero-AI Privacy

    private var contextAndPrivacyCard: some View {
        OraAISettingsCard(theme: theme) {
            VStack(alignment: .leading, spacing: 0) {
                OraAISettingsRow(
                    title: "預設附帶目前網頁內容",
                    subtitle: "新對話預設帶入目前分頁摘要",
                    theme: theme
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { configStore.settings.includePageContextByDefault },
                            set: { configStore.setIncludePageContextByDefault($0) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(OraAISettingsToggleStyle(theme: theme))
                }

                OraAISettingsDivider(theme: theme)

                OraAISettingsRow(
                    title: "Ora AI 側邊欄敏感網域保護（Zero-AI）",
                    subtitle: "與「隱私權和安全性」的 Zero-AI 開關同時關閉時，經 Touch ID 驗證將自動解除所有可放寬安全防線供安全測試；重新開啟任一 Zero-AI 開關即可自動加回全部防線",
                    theme: theme
                ) {
                    HStack(spacing: 10) {
                        if let onOpenPrivacySecuritySettings {
                            Button("前往全域防護") {
                                onOpenPrivacySecuritySettings()
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(theme.accent)
                        }
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { configStore.settings.respectZeroAIDomains },
                                set: { newValue in
                                    if let handler = onToggleZeroAIProtection {
                                        Task { @MainActor in
                                            let ok = await handler(newValue)
                                            if !ok && !newValue {
                                                errorBannerMessage = "未通過 Touch ID / 系統密碼驗證，已維持安全防線開啟。"
                                            } else {
                                                errorBannerMessage = nil
                                            }
                                        }
                                    } else {
                                        configStore.setRespectZeroAIDomains(newValue)
                                    }
                                }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(OraAISettingsToggleStyle(theme: theme))
                    }
                }

                OraAISettingsDivider(theme: theme)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("系統提示詞")
                            .font(.system(size: 14, weight: .regular))
                            .foregroundStyle(theme.primaryText)
                        Spacer()
                        Button("還原預設") {
                            draftSystemPrompt = OraAISettingsSnapshot.defaultSystemPrompt
                            configStore.setSystemPrompt(draftSystemPrompt)
                            errorBannerMessage = nil
                            flashSavedIndicator("systemPrompt")
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.accent)
                    }

                    TextEditor(text: $draftSystemPrompt)
                        .font(.system(size: 12.5))
                        .foregroundStyle(theme.primaryText)
                        .scrollContentBackground(.hidden)
                        .padding(8)
                        .frame(height: 76)
                        .background(theme.inputBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(theme.controlBorder, lineWidth: 1)
                        )

                    HStack {
                        Spacer()
                        OraAISettingsOutlineButton(
                            title: savedIndicatorTag == "systemPrompt" ? "已儲存" : "儲存",
                            theme: theme
                        ) {
                            configStore.setSystemPrompt(draftSystemPrompt)
                            draftSystemPrompt = configStore.settings.systemPrompt
                            errorBannerMessage = nil
                            flashSavedIndicator("systemPrompt")
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }
        }
    }

    // MARK: - Card 3: Provider API Keys (macOS Keychain) & Endpoints

    private var providerKeysAndEndpointsCard: some View {
        OraAISettingsCard(theme: theme) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("API 金鑰與端點")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(theme.primaryText)
                        Text("儲存於 macOS 鑰匙圈，與「AI 引擎與金鑰」同步")
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.secondaryText)
                    }

                    Spacer(minLength: 8)

                    if let onOpenAIEnginesSettings {
                        OraAISettingsOutlineButton(title: "前往 AI 金鑰", theme: theme) {
                            onOpenAIEnginesSettings()
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)

                ForEach(OraAIProvider.allCases) { provider in
                    OraAISettingsDivider(theme: theme)
                    providerStatusRow(provider)
                }

                OraAISettingsDivider(theme: theme)

                // Shared Ollama local endpoint
                VStack(alignment: .leading, spacing: 8) {
                    Text("Ollama 本機端點")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(theme.primaryText)

                    HStack(spacing: 10) {
                        OraAISettingsTextField(
                            placeholder: OraAIConfigStore.defaultOllamaEndpoint,
                            text: $draftOllamaEndpoint,
                            theme: theme
                        )

                        OraAISettingsOutlineButton(
                            title: savedIndicatorTag == "ollama" ? "已儲存" : "儲存",
                            theme: theme
                        ) {
                            if configStore.saveOllamaEndpoint(draftOllamaEndpoint) {
                                draftOllamaEndpoint = configStore.settings.ollamaEndpoint
                                errorBannerMessage = nil
                                flashSavedIndicator("ollama")
                            } else {
                                errorBannerMessage = "Ollama 端點必須為有效的 http:// 或 https:// 網址，且不可包含帳號密碼。"
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 13)

                OraAISettingsDivider(theme: theme)

                // Custom OpenAI-compatible endpoint
                VStack(alignment: .leading, spacing: 8) {
                    Text("自訂 OpenAI 相容端點")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(theme.primaryText)

                    HStack(spacing: 10) {
                        OraAISettingsTextField(
                            placeholder: OraAIProvider.customOpenAICompatible.defaultBaseURL,
                            text: $draftCustomEndpoint,
                            theme: theme
                        )

                        OraAISettingsOutlineButton(
                            title: savedIndicatorTag == "customEndpoint" ? "已儲存" : "儲存",
                            theme: theme
                        ) {
                            if configStore.saveCustomOpenAIEndpoint(draftCustomEndpoint) {
                                draftCustomEndpoint = configStore.settings.customOpenAIEndpoint
                                errorBannerMessage = nil
                                flashSavedIndicator("customEndpoint")
                            } else {
                                errorBannerMessage = "自訂端點必須為有效的 http:// 或 https:// 網址，且不可包含帳號密碼。"
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 13)
            }
        }
    }

    private func providerStatusRow(_ provider: OraAIProvider) -> some View {
        let hasKey = configStore.configuredProviders.contains(provider)
        let isExpanded = expandedKeyProvider == provider
        let draftTrimmed = (draftAPIKeys[provider] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.displayName)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(theme.primaryText)
                    Text(provider.subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondaryText)
                }

                Spacer(minLength: 8)

                statusBadge(for: provider, hasKey: hasKey)

                if provider.secretKeyIdentifier != nil {
                    OraAISettingsOutlineButton(
                        title: isExpanded ? "收合" : (hasKey ? "更新" : "設定"),
                        theme: theme
                    ) {
                        expandedKeyProvider = isExpanded ? nil : provider
                    }
                }
            }

            if isExpanded, provider.secretKeyIdentifier != nil {
                HStack(spacing: 8) {
                    OraAISettingsSecureField(
                        placeholder: provider.keyPlaceholder,
                        text: Binding(
                            get: { draftAPIKeys[provider] ?? "" },
                            set: { draftAPIKeys[provider] = $0 }
                        ),
                        theme: theme
                    )

                    OraAISettingsPrimaryButton(
                        title: "儲存",
                        isDisabled: draftTrimmed.isEmpty,
                        theme: theme
                    ) {
                        saveKey(for: provider)
                    }

                    if hasKey {
                        OraAISettingsOutlineButton(
                            title: "清除",
                            tint: .red,
                            theme: theme
                        ) {
                            clearKey(for: provider)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func statusBadge(for provider: OraAIProvider, hasKey: Bool) -> some View {
        if provider.secretKeyIdentifier == nil {
            Text("免金鑰")
                .font(.system(size: 11, weight: .semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.green.opacity(0.16))
                .foregroundStyle(Color(red: 0.30, green: 0.82, blue: 0.48))
                .clipShape(Capsule())
        } else if hasKey {
            Text("已設定 (••••••••)")
                .font(.system(size: 11, weight: .semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.green.opacity(0.16))
                .foregroundStyle(Color(red: 0.30, green: 0.82, blue: 0.48))
                .clipShape(Capsule())
        } else {
            Text(provider.requiresAPIKey ? "未設定" : "未設定（選填）")
                .font(.system(size: 11, weight: .semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(theme.secondaryText.opacity(0.14))
                .foregroundStyle(theme.secondaryText)
                .clipShape(Capsule())
        }
    }

    // MARK: - Card 4: External MCP Servers (Bidirectional MCP Client)

    private var externalMcpServersCard: some View {
        let enabledToolCount = mcpManager.activeTools().count

        return OraAISettingsCard(theme: theme) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text("外部 MCP 伺服器（MCP Client）")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(theme.primaryText)

                            if enabledToolCount > 0 {
                                Text("\(enabledToolCount) 個工具就緒")
                                    .font(.system(size: 11, weight: .semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(Color.green.opacity(0.16))
                                    .foregroundStyle(Color(red: 0.30, green: 0.82, blue: 0.48))
                                    .clipShape(Capsule())
                            }
                        }

                        Text("讓 Ora AI 直接呼叫外部工具（憑證僅存於 macOS 鑰匙圈）")
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.secondaryText)
                    }

                    Spacer(minLength: 8)

                    OraAISettingsDropdown(
                        selectionTitle: "套用範本",
                        width: 118,
                        theme: theme,
                        itemsProvider: {
                            OraMcpServerTemplate.builtInTemplates.map { template in
                                .action(title: "\(template.name) (\(template.transport.shortBadge))") {
                                    beginAddingFromTemplate(template)
                                }
                            }
                        }
                    )

                    OraAISettingsOutlineButton(
                        title: isMcpEditorPresented && editingMcpServerID == nil ? "收合" : "自訂",
                        theme: theme
                    ) {
                        if isMcpEditorPresented && editingMcpServerID == nil {
                            isMcpEditorPresented = false
                        } else {
                            beginAddingCustomMcpServer()
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)

                if isMcpEditorPresented {
                    OraAISettingsDivider(theme: theme)
                    mcpServerEditorForm
                }

                if mcpManager.servers.isEmpty {
                    OraAISettingsDivider(theme: theme)
                    VStack(alignment: .leading, spacing: 10) {
                        Text("尚未設定外部 MCP 伺服器，可點選下方範本快速建立：")
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.secondaryText)

                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 126), spacing: 8)],
                            alignment: .leading,
                            spacing: 8
                        ) {
                            ForEach(OraMcpServerTemplate.builtInTemplates) { template in
                                Button {
                                    beginAddingFromTemplate(template)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: template.symbolName)
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(theme.accent)
                                        Text(template.name)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(theme.primaryText)
                                            .lineLimit(1)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 10)
                                    .frame(height: 30)
                                    .background(theme.dropdownBackground)
                                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .stroke(theme.controlBorder, lineWidth: 1)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                } else {
                    ForEach(mcpManager.servers) { server in
                        OraAISettingsDivider(theme: theme)
                        mcpServerRow(server)
                    }
                }
            }
        }
    }

    private func mcpServerRow(_ server: OraMcpServerConfig) -> some View {
        let isTesting = testingMcpServerIDs.contains(server.id)
        let state = mcpManager.connectionStates[server.id] ?? .disconnected
        let isToolsExpanded = expandedMcpToolServerIDs.contains(server.id)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Circle()
                    .fill(mcpStatusDotColor(state: state, server: server))
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(server.name)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(theme.primaryText)

                        Text(server.transport.shortBadge)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(theme.subtleSurface)
                            .foregroundStyle(theme.secondaryText)
                            .clipShape(RoundedRectangle(cornerRadius: 4))

                        if !server.cachedTools.isEmpty {
                            Text("\(server.cachedTools.count) 工具")
                                .font(.system(size: 10.5, weight: .medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(theme.accent.opacity(0.14))
                                .foregroundStyle(theme.accent)
                                .clipShape(Capsule())
                        }
                    }

                    Text(mcpServerEndpointSummary(server))
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(theme.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 6)

                Toggle(
                    "",
                    isOn: Binding(
                        get: { server.isEnabled },
                        set: { mcpManager.setServerEnabled(id: server.id, enabled: $0) }
                    )
                )
                .labelsHidden()
                .toggleStyle(OraAISettingsToggleStyle(theme: theme))

                OraAISettingsOutlineButton(
                    title: isTesting ? "測試中…" : "測試連線",
                    isDisabled: isTesting,
                    theme: theme
                ) {
                    Task {
                        await testAndSyncMcpServer(server.id)
                    }
                }

                OraAISettingsOutlineButton(title: "編輯", theme: theme) {
                    beginEditingMcpServer(server)
                }

                OraAISettingsOutlineButton(title: "刪除", tint: .red, theme: theme) {
                    mcpServerErrors.removeValue(forKey: server.id)
                    expandedMcpToolServerIDs.remove(server.id)
                    if editingMcpServerID == server.id {
                        isMcpEditorPresented = false
                        editingMcpServerID = nil
                    }
                    mcpManager.removeServer(id: server.id)
                }
            }

            if let errMsg = mcpServerErrors[server.id] {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(OraAITheme.hex(0xFF6B6B))
                        .padding(.top, 1)
                    Text(errMsg)
                        .font(.system(size: 11.5))
                        .foregroundStyle(OraAITheme.hex(0xFF6B6B))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button {
                        mcpServerErrors.removeValue(forKey: server.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(theme.secondaryText)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(OraAITheme.hex(0xFF6B6B).opacity(0.10))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

            if !server.cachedTools.isEmpty {
                Button {
                    if isToolsExpanded {
                        expandedMcpToolServerIDs.remove(server.id)
                    } else {
                        expandedMcpToolServerIDs.insert(server.id)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isToolsExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(isToolsExpanded ? "隱藏工具清單" : "檢視已同步工具（\(server.cachedTools.count)）")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(theme.accent)
                }
                .buttonStyle(.plain)

                if isToolsExpanded {
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(server.cachedTools) { tool in
                                HStack(alignment: .top, spacing: 6) {
                                    Text(tool.name)
                                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(theme.primaryText)
                                    if tool.isPotentialWriteTool {
                                        Text("寫入")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.orange.opacity(0.16))
                                            .foregroundStyle(.orange)
                                            .clipShape(Capsule())
                                    }
                                    if !tool.description.isEmpty {
                                        Text(tool.description)
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(theme.secondaryText)
                                            .lineLimit(2)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                    .frame(maxHeight: 140)
                    .padding(10)
                    .background(theme.subtleSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var mcpServerEditorForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(editingMcpServerID == nil ? "新增外部 MCP 伺服器" : "編輯外部 MCP 伺服器")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(theme.primaryText)
                Spacer()
                Button("取消") {
                    isMcpEditorPresented = false
                    editingMcpServerID = nil
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(theme.secondaryText)
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("名稱")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.secondaryText)
                    imeInputBox(placeholder: "例如：Obsidian 或 GitHub", text: $mcpDraftName, autoFocus: true)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("連線方式")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.secondaryText)
                    OraAISettingsDropdown(
                        selectionTitle: mcpDraftTransport.displayName,
                        width: 170,
                        theme: theme,
                        itemsProvider: {
                            OraMcpTransportKind.allCases.map { kind in
                                .action(title: kind.displayName, isSelected: kind == mcpDraftTransport) {
                                    mcpDraftTransport = kind
                                }
                            }
                        }
                    )
                }
            }

            if mcpDraftTransport == .stdio {
                VStack(alignment: .leading, spacing: 4) {
                    Text("可執行檔命令（禁止殼層符號）")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.secondaryText)
                    imeInputBox(placeholder: "npx 或 /opt/homebrew/bin/npx", text: $mcpDraftCommand)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("參數（每行一項，依序傳遞）")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.secondaryText)
                    TextEditor(text: $mcpDraftArgumentsText)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(theme.primaryText)
                        .scrollContentBackground(.hidden)
                        .padding(8)
                        .frame(height: 66)
                        .background(theme.inputBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(theme.controlBorder, lineWidth: 1)
                        )
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("工作目錄（選填）")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.secondaryText)
                    imeInputBox(placeholder: "~/Documents", text: $mcpDraftWorkingDirectory)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("非敏感環境變數（選填，每行 KEY=VALUE）")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.secondaryText)
                    TextEditor(text: $mcpDraftEnvPlaintextLines)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(theme.primaryText)
                        .scrollContentBackground(.hidden)
                        .padding(8)
                        .frame(height: 48)
                        .background(theme.inputBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(theme.controlBorder, lineWidth: 1)
                        )
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("密鑰環境變數（僅存於 macOS 鑰匙圈）")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.secondaryText)

                    if !mcpDraftSecretEnvNames.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(mcpDraftSecretEnvNames, id: \.self) { varName in
                                let stored = editingMcpServerID.map {
                                    mcpManager.hasSecretEnvValue(varName: varName, forServerID: $0)
                                } ?? false
                                Text("\(varName)\(stored ? " (••••••••)" : "")")
                                    .font(.system(size: 11, design: .monospaced))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(theme.subtleSurface)
                                    .foregroundStyle(theme.primaryText)
                                    .clipShape(Capsule())
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        imeInputBox(placeholder: "變數名稱（如 NOTION_TOKEN）", text: $mcpDraftSecretEnvVarName)
                            .frame(maxWidth: 210)
                        OraAISettingsSecureField(
                            placeholder: "貼上密鑰值（留空不變更）",
                            text: $mcpDraftSecretEnvValue,
                            theme: theme
                        )
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Streamable HTTP 端點網址")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.secondaryText)
                    imeInputBox(placeholder: "https://mcp.linear.app/mcp", text: $mcpDraftEndpointURL)
                }

                VStack(alignment: .leading, spacing: 4) {
                    let hasStoredBearer = editingMcpServerID.map {
                        mcpManager.hasBearerToken(forServerID: $0)
                    } ?? false
                    HStack {
                        Text("Bearer Token（僅存於 macOS 鑰匙圈）")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(theme.secondaryText)
                        if hasStoredBearer {
                            Text("已設定 (••••••••)")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Color(red: 0.30, green: 0.82, blue: 0.48))
                        }
                    }
                    OraAISettingsSecureField(
                        placeholder: hasStoredBearer ? "留空維持現有 Token，或輸入新 Token 覆寫" : "選填 Bearer Token",
                        text: $mcpDraftBearerToken,
                        theme: theme
                    )
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("自訂非敏感 Headers（選填，每行 Key: Value）")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.secondaryText)
                    TextEditor(text: $mcpDraftCustomHeadersLines)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(theme.primaryText)
                        .scrollContentBackground(.hidden)
                        .padding(8)
                        .frame(height: 48)
                        .background(theme.inputBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(theme.controlBorder, lineWidth: 1)
                        )
                }
            }

            HStack(spacing: 10) {
                Toggle("", isOn: $mcpDraftRequireWriteConfirmation)
                    .labelsHidden()
                    .toggleStyle(OraAISettingsToggleStyle(theme: theme))
                Text("執行寫入或刪除工具前要求使用者確認")
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.primaryText)
                Spacer()
                OraAISettingsPrimaryButton(title: "儲存伺服器", theme: theme) {
                    saveMcpServerDraft()
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(theme.subtleSurface.opacity(0.65))
    }

    private func imeInputBox(
        placeholder: String,
        text: Binding<String>,
        autoFocus: Bool = false
    ) -> some View {
        NativeIMETextField(
            placeholder,
            text: text,
            fontSize: 13,
            autoFocus: autoFocus
        )
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(theme.inputBackground)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(theme.controlBorder, lineWidth: 1)
        )
    }

    private func mcpStatusDotColor(state: OraMcpConnectionState, server: OraMcpServerConfig) -> Color {
        if !server.isEnabled {
            return theme.secondaryText.opacity(0.35)
        }
        switch state {
        case .connected:
            return Color(red: 0.30, green: 0.82, blue: 0.48)
        case .connecting:
            return .orange
        case .failed:
            return OraAITheme.hex(0xFF6B6B)
        case .disconnected:
            return server.cachedTools.isEmpty
                ? theme.secondaryText.opacity(0.45)
                : theme.accent
        }
    }

    private func mcpServerEndpointSummary(_ server: OraMcpServerConfig) -> String {
        switch server.transport {
        case .stdio:
            let joinedArgs = server.arguments.joined(separator: " ")
            return joinedArgs.isEmpty ? server.command : "\(server.command) \(joinedArgs)"
        case .streamableHTTP:
            return server.endpointURL
        }
    }

    private func beginAddingFromTemplate(_ template: OraMcpServerTemplate) {
        editingMcpServerID = nil
        mcpDraftName = template.name
        mcpDraftTransport = template.transport
        mcpDraftCommand = template.command
        mcpDraftArgumentsText = template.arguments.joined(separator: "\n")
        mcpDraftWorkingDirectory = ""
        mcpDraftEnvPlaintextLines = template.defaultEnvPlaintext
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "\n")
        mcpDraftSecretEnvNames = template.defaultSecretEnvVarNames
        mcpDraftSecretEnvVarName = template.defaultSecretEnvVarNames.first ?? ""
        mcpDraftSecretEnvValue = ""
        mcpDraftEndpointURL = template.endpointURL
        mcpDraftCustomHeadersLines = ""
        mcpDraftBearerToken = ""
        mcpDraftRequireWriteConfirmation = true
        isMcpEditorPresented = true
        errorBannerMessage = nil
    }

    private func beginAddingCustomMcpServer() {
        editingMcpServerID = nil
        mcpDraftName = ""
        mcpDraftTransport = .stdio
        mcpDraftCommand = "npx"
        mcpDraftArgumentsText = ""
        mcpDraftWorkingDirectory = ""
        mcpDraftEnvPlaintextLines = ""
        mcpDraftSecretEnvNames = []
        mcpDraftSecretEnvVarName = ""
        mcpDraftSecretEnvValue = ""
        mcpDraftEndpointURL = "http://127.0.0.1:8080/mcp"
        mcpDraftCustomHeadersLines = ""
        mcpDraftBearerToken = ""
        mcpDraftRequireWriteConfirmation = true
        isMcpEditorPresented = true
        errorBannerMessage = nil
    }

    private func beginEditingMcpServer(_ server: OraMcpServerConfig) {
        editingMcpServerID = server.id
        mcpDraftName = server.name
        mcpDraftTransport = server.transport
        mcpDraftCommand = server.command
        mcpDraftArgumentsText = server.arguments.joined(separator: "\n")
        mcpDraftWorkingDirectory = server.workingDirectory ?? ""
        mcpDraftEnvPlaintextLines = server.envPlaintext
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "\n")
        mcpDraftSecretEnvNames = server.secretEnvVarNames
        mcpDraftSecretEnvVarName = server.secretEnvVarNames.first ?? ""
        mcpDraftSecretEnvValue = ""
        mcpDraftEndpointURL = server.endpointURL
        mcpDraftCustomHeadersLines = server.customHeaders
            .sorted { $0.key < $1.key }
            .map { "\($0.key): \($0.value)" }
            .joined(separator: "\n")
        mcpDraftBearerToken = ""
        mcpDraftRequireWriteConfirmation = server.requireConfirmationForWriteTools
        isMcpEditorPresented = true
        errorBannerMessage = nil
    }

    private func saveMcpServerDraft() {
        NativeIMETextField.commitActiveIMEComposition()

        let args = mcpDraftArgumentsText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var envPlain: [String: String] = [:]
        for line in mcpDraftEnvPlaintextLines.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eqIdx = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[..<eqIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let val = String(trimmed[trimmed.index(after: eqIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty {
                envPlain[key] = val
            }
        }

        var customHeaders: [String: String] = [:]
        for line in mcpDraftCustomHeadersLines.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let colonIdx = trimmed.firstIndex(of: ":") else { continue }
            let key = String(trimmed[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let val = String(trimmed[trimmed.index(after: colonIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty {
                customHeaders[key] = val
            }
        }

        var secretNames = mcpDraftSecretEnvNames
        let trimmedSecretVarName = mcpDraftSecretEnvVarName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSecretVarVal = mcpDraftSecretEnvValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSecretVarName.isEmpty && !secretNames.contains(trimmedSecretVarName) {
            secretNames.append(trimmedSecretVarName)
        }

        let existing = editingMcpServerID.flatMap { id in
            mcpManager.servers.first(where: { $0.id == id })
        }
        let targetID = existing?.id ?? UUID().uuidString.lowercased()
        let trimmedBearer = mcpDraftBearerToken.trimmingCharacters(in: .whitespacesAndNewlines)

        let config = OraMcpServerConfig(
            id: targetID,
            name: mcpDraftName,
            transport: mcpDraftTransport,
            isEnabled: existing?.isEnabled ?? true,
            command: mcpDraftCommand,
            arguments: args,
            workingDirectory: mcpDraftWorkingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nil
                : mcpDraftWorkingDirectory.trimmingCharacters(in: .whitespacesAndNewlines),
            envPlaintext: envPlain,
            secretEnvVarNames: secretNames,
            endpointURL: mcpDraftEndpointURL,
            customHeaders: customHeaders,
            requiresBearerToken: (existing?.requiresBearerToken ?? false) || !trimmedBearer.isEmpty,
            requireConfirmationForWriteTools: mcpDraftRequireWriteConfirmation,
            cachedTools: existing?.cachedTools ?? [],
            lastSyncedAt: existing?.lastSyncedAt,
            templateID: existing?.templateID
        )

        do {
            if existing != nil {
                try mcpManager.updateServer(config)
            } else {
                _ = try mcpManager.addServer(config)
            }

            if mcpDraftTransport == .stdio && !trimmedSecretVarName.isEmpty && !trimmedSecretVarVal.isEmpty {
                try mcpManager.saveSecretEnvValue(trimmedSecretVarVal, varName: trimmedSecretVarName, forServerID: targetID)
            }
            if mcpDraftTransport == .streamableHTTP && !trimmedBearer.isEmpty {
                try mcpManager.saveBearerToken(trimmedBearer, forServerID: targetID)
            }

            // Immediately wipe secret drafts from UI memory.
            mcpDraftSecretEnvValue = ""
            mcpDraftBearerToken = ""
            isMcpEditorPresented = false
            editingMcpServerID = nil
            errorBannerMessage = nil
        } catch {
            errorBannerMessage = error.localizedDescription
        }
    }

    private func testAndSyncMcpServer(_ serverID: String) async {
        guard !testingMcpServerIDs.contains(serverID) else { return }
        testingMcpServerIDs.insert(serverID)
        mcpServerErrors.removeValue(forKey: serverID)
        defer { testingMcpServerIDs.remove(serverID) }

        do {
            let tools = try await mcpManager.testConnectionAndSyncTools(serverID: serverID)
            if !tools.isEmpty {
                expandedMcpToolServerIDs.insert(serverID)
            }
        } catch {
            mcpServerErrors[serverID] = error.localizedDescription
        }
    }

    // MARK: - Card 5: Conversation History Maintenance

    private var conversationDataCard: some View {
        OraAISettingsCard(theme: theme) {
            OraAISettingsRow(
                title: "清除 Ora AI 對話紀錄",
                subtitle: "共 \(configStore.conversations.count) 則對話、\(configStore.totalMessageCount) 條訊息（不影響 API 金鑰）",
                theme: theme
            ) {
                if isConfirmingClearHistory {
                    HStack(spacing: 8) {
                        OraAISettingsOutlineButton(title: "取消", theme: theme) {
                            isConfirmingClearHistory = false
                        }
                        OraAISettingsOutlineButton(title: "確認清除", tint: .red, theme: theme) {
                            configStore.clearAllConversations()
                            isConfirmingClearHistory = false
                            errorBannerMessage = nil
                            onConversationsCleared?()
                        }
                    }
                } else {
                    OraAISettingsOutlineButton(
                        title: "清除對話紀錄",
                        tint: .red,
                        isDisabled: configStore.conversations.isEmpty,
                        theme: theme
                    ) {
                        isConfirmingClearHistory = true
                    }
                }
            }
        }
    }

    // MARK: - Helpers & Actions

    private var selectedOpenRouterFreeModelTitle: String {
        if configStore.settings.selectedProvider == .openRouter,
           let match = configStore.openRouterFreeModels.first(where: { $0.id == configStore.settings.selectedModelID }) {
            return match.displayName
        }
        return configStore.openRouterFreeModels.first?.displayName ?? OraAIModelCatalog.defaultOpenRouterFreeModelID
    }

    private var openRouterModelsSubtitle: String {
        if let updated = configStore.freeModelsLastUpdated {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .short
            return "上次更新：\(formatter.localizedString(for: updated, relativeTo: Date()))"
        }
        return "管理 OpenRouter 免費模型"
    }

    private func syncDraftsFromStore() {
        draftCustomModelID = configStore.settings.customModelID
        draftSystemPrompt = configStore.settings.systemPrompt
        draftOllamaEndpoint = configStore.settings.ollamaEndpoint
        draftCustomEndpoint = configStore.settings.customOpenAIEndpoint
    }

    private func flashSavedIndicator(_ tag: String) {
        savedIndicatorTag = tag
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.2))
            if savedIndicatorTag == tag {
                savedIndicatorTag = nil
            }
        }
    }

    private func refreshOpenRouterFreeModels() async {
        guard !isRefreshingFreeModels else { return }
        isRefreshingFreeModels = true
        defer { isRefreshingFreeModels = false }

        let apiKey = try? configStore.loadAPIKey(for: .openRouter)
        do {
            let models = try await client.fetchOpenRouterFreeModels(apiKey: apiKey)
            if !models.isEmpty {
                configStore.updateOpenRouterFreeModels(models)
            }
            errorBannerMessage = nil
            flashSavedIndicator("freeModels")
        } catch {
            errorBannerMessage = "無法重新整理 OpenRouter 免費模型，已維持目前清單：\(error.localizedDescription)"
        }
    }

    private func saveKey(for provider: OraAIProvider) {
        let raw = draftAPIKeys[provider] ?? ""
        do {
            try configStore.saveAPIKey(raw, for: provider)
            draftAPIKeys[provider] = ""
            expandedKeyProvider = nil
            errorBannerMessage = nil
        } catch {
            errorBannerMessage = error.localizedDescription
        }
    }

    private func clearKey(for provider: OraAIProvider) {
        do {
            try configStore.clearAPIKey(for: provider)
            draftAPIKeys[provider] = ""
            expandedKeyProvider = nil
            errorBannerMessage = nil
        } catch {
            errorBannerMessage = error.localizedDescription
        }
    }
}

/// Self-owning convenience wrapper for embedding `OraAISettingsView` when the caller
/// passes a `PrismKeychainStore` directly without managing an external `OraAIConfigStore`.
@MainActor
public struct OraAIEmbeddedSettingsView: View {
    @StateObject private var configStore: OraAIConfigStore
    @StateObject private var mcpManager: OraMcpClientManager
    private let client: OraAIClient
    private let onOpenAIEnginesSettings: (() -> Void)?
    private let onConversationsCleared: (() -> Void)?

    @MainActor
    public init(
        keychainStore: PrismKeychainStore = .system(),
        userDefaults: UserDefaults? = .standard,
        client: OraAIClient = OraAIClient(),
        onOpenAIEnginesSettings: (() -> Void)? = nil,
        onConversationsCleared: (() -> Void)? = nil
    ) {
        _configStore = StateObject(
            wrappedValue: OraAIConfigStore(
                keychainStore: keychainStore,
                userDefaults: userDefaults
            )
        )
        _mcpManager = StateObject(
            wrappedValue: OraMcpClientManager(
                keychainStore: keychainStore,
                userDefaults: userDefaults
            )
        )
        self.client = client
        self.onOpenAIEnginesSettings = onOpenAIEnginesSettings
        self.onConversationsCleared = onConversationsCleared
    }

    public var body: some View {
        OraAISettingsView(
            configStore: configStore,
            mcpManager: mcpManager,
            client: client,
            onOpenAIEnginesSettings: onOpenAIEnginesSettings,
            onConversationsCleared: onConversationsCleared
        )
    }
}

// MARK: - Brave Nala-Aligned Settings Controls (Internal to OraAI)

private struct OraAISettingsCard<Content: View>: View {
    let theme: OraAITheme
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(theme.hairlineBorder, lineWidth: 1)
            )
    }
}

private struct OraAISettingsRow<Control: View>: View {
    let title: String
    let subtitle: String?
    let theme: OraAITheme
    @ViewBuilder let control: () -> Control

    init(
        title: String,
        subtitle: String? = nil,
        theme: OraAITheme,
        @ViewBuilder control: @escaping () -> Control
    ) {
        self.title = title
        self.subtitle = subtitle
        self.theme = theme
        self.control = control
    }

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(theme.primaryText)

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 12)

            control()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }
}

private struct OraAISettingsDivider: View {
    let theme: OraAITheme

    var body: some View {
        Rectangle()
            .fill(theme.hairlineBorder)
            .frame(height: 1)
    }
}

private struct OraAISettingsToggleStyle: ToggleStyle {
    let theme: OraAITheme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                configuration.isOn.toggle()
            }
        } label: {
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule()
                    .fill(configuration.isOn ? theme.accent : theme.toggleOffTrack)
                    .frame(width: 42, height: 24)

                Circle()
                    .fill(configuration.isOn ? theme.toggleOnKnob : Color.white)
                    .frame(width: 18, height: 18)
                    .padding(3)
            }
            .opacity(isEnabled ? 1.0 : 0.45)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct OraAISettingsDropdown: View {
    let selectionTitle: String
    var width: CGFloat = 210
    let theme: OraAITheme
    let itemsProvider: @MainActor () -> [OraAINativeMenuItem]

    @StateObject private var presenter = OraAINativeMenuPresenter()
    @State private var isHovered = false

    var body: some View {
        Button {
            presenter.popUp(items: itemsProvider(), minimumWidth: width)
        } label: {
            HStack(spacing: 8) {
                Text(selectionTitle)
                    .font(.system(size: 13))
                    .foregroundStyle(theme.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.secondaryText)
            }
            .padding(.horizontal, 12)
            .frame(width: width, height: 34)
            .background(theme.dropdownBackground)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(isHovered ? theme.outlineButtonBorder : theme.controlBorder, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .background(OraAINativeMenuAnchorRepresentable(presenter: presenter))
        .frame(width: width, height: 34)
        .accessibilityLabel(selectionTitle)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

private struct OraAISettingsOutlineButton: View {
    let title: String
    var tint: Color? = nil
    var isDisabled: Bool = false
    let theme: OraAITheme
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let strokeColor = tint?.opacity(0.55) ?? theme.outlineButtonBorder
        let labelColor = tint ?? theme.primaryText

        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(labelColor)
                .padding(.horizontal, 16)
                .frame(height: 34)
                .background(
                    Capsule()
                        .fill(isHovered ? theme.hoverBackground : Color.clear)
                )
                .overlay(
                    Capsule()
                        .stroke(strokeColor, lineWidth: 1)
                )
                .opacity(isDisabled ? 0.45 : 1.0)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

private struct OraAISettingsPrimaryButton: View {
    let title: String
    var isDisabled: Bool = false
    let theme: OraAITheme
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.isDark ? OraAITheme.hex(0x14151A) : Color.white)
                .padding(.horizontal, 16)
                .frame(height: 34)
                .background(Capsule().fill(theme.accent))
                .opacity(isDisabled ? 0.45 : 1.0)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
    }
}

private struct OraAISettingsTextField: View {
    let placeholder: String
    @Binding var text: String
    let theme: OraAITheme

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .foregroundStyle(theme.primaryText)
            .padding(.horizontal, 11)
            .frame(height: 34)
            .background(theme.inputBackground)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(theme.controlBorder, lineWidth: 1)
            )
    }
}

private struct OraAISettingsSecureField: View {
    let placeholder: String
    @Binding var text: String
    let theme: OraAITheme

    var body: some View {
        SecureField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .foregroundStyle(theme.primaryText)
            .padding(.horizontal, 11)
            .frame(height: 34)
            .background(theme.inputBackground)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(theme.controlBorder, lineWidth: 1)
            )
    }
}

private struct OraAISettingsErrorBanner: View {
    let message: String
    let theme: OraAITheme
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.octagon.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(OraAITheme.hex(0xFF6B6B))
                .padding(.top, 1)

            Text(message)
                .font(.system(size: 12.5))
                .foregroundStyle(OraAITheme.hex(0xFF6B6B))
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.secondaryText)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("關閉錯誤訊息")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(OraAITheme.hex(0xFF6B6B).opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(OraAITheme.hex(0xFF6B6B).opacity(0.24), lineWidth: 1)
        )
    }
}
