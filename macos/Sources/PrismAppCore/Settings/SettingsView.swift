import PrismCoreService
import PrismSecurity
import SwiftUI

/// Native SwiftUI content embedded inside `SettingsWindowController` (`Cmd+,`).
public struct SettingsView: View {
    @ObservedObject private var viewModel: SettingsViewModel

    public init(viewModel: SettingsViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        TabView(selection: $viewModel.selectedTab) {
            aiEnginesTab
                .tabItem {
                    Label(SettingsTab.aiEngines.title, systemImage: SettingsTab.aiEngines.symbolName)
                }
                .tag(SettingsTab.aiEngines)

            appearanceTab
                .tabItem {
                    Label(SettingsTab.appearance.title, systemImage: SettingsTab.appearance.symbolName)
                }
                .tag(SettingsTab.appearance)

            securityTab
                .tabItem {
                    Label(SettingsTab.security.title, systemImage: SettingsTab.security.symbolName)
                }
                .tag(SettingsTab.security)
        }
        .padding(16)
        .frame(minWidth: 620, minHeight: 520)
    }

    // MARK: - Tab 1: AI Engines & Keys (macOS Keychain Only)

    private var aiEnginesTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(.green)
                    Text("All API keys and OAuth tokens are stored exclusively in macOS Keychain (This Device Only) and are never written to plaintext files or SQLite.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let status = viewModel.keyStatusMessage {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                if let error = viewModel.keyErrorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                ForEach(ProviderKeyDescriptor.allProviders) { provider in
                    providerKeyRow(provider)
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    Text("Local Ollama Endpoint")
                        .font(.headline)
                    Text("Run 100% local Zero-Data-Retention models with no API key required.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack {
                        TextField("http://127.0.0.1:11434", text: $viewModel.ollamaEndpoint)
                            .textFieldStyle(.roundedBorder)
                        Button("Save Endpoint") {
                            viewModel.saveOllamaEndpoint(viewModel.ollamaEndpoint)
                        }
                    }
                }
            }
            .padding(8)
        }
    }

    private func providerKeyRow(_ provider: ProviderKeyDescriptor) -> some View {
        let configured = viewModel.isSecretConfigured(provider.identifier)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.title)
                        .font(.subheadline.weight(.semibold))
                    Text(provider.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(configured ? "Configured (••••••••)" : "Not Set")
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(configured ? Color.green.opacity(0.15) : Color.secondary.opacity(0.12))
                    .foregroundStyle(configured ? .green : .secondary)
                    .clipShape(Capsule())
            }

            HStack {
                SecureField(provider.placeholder, text: Binding(
                    get: { viewModel.draftInputs[provider.identifier] ?? "" },
                    set: { viewModel.draftInputs[provider.identifier] = $0 }
                ))
                .textFieldStyle(.roundedBorder)

                Button("Save") {
                    viewModel.saveDraftSecret(for: provider.identifier)
                }
                .disabled((viewModel.draftInputs[provider.identifier] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if configured {
                    Button("Clear", role: .destructive) {
                        viewModel.clearSecret(for: provider.identifier)
                    }
                }
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Tab 2: Appearance, 44px Native Side Panel & Stateful Tab Hibernation

    private var appearanceTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let status = viewModel.appearanceStatusMessage {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.green)
                }

                GroupBox("原生 44px 側邊欄（Native Side Panel Rail）") {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle(
                            "啟用原生 44px 貼右側邊欄（支援 6px 貼邊折疊與全螢幕自動隱藏）",
                            isOn: Binding(
                                get: { viewModel.isSidePanelEnabled },
                                set: { viewModel.setSidePanelEnabled($0) }
                            )
                        )

                        Text("關閉側邊欄時將立即物理銷毀獨立 CEF WebContents，徹底歸零額外 RAM 佔用。")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Divider()

                        Toggle(
                            "預設允許 AI 讀取側邊欄（Allow AI Read for @sidepanel）",
                            isOn: Binding(
                                get: { viewModel.defaultSidePanelAiReadEnabled },
                                set: { viewModel.setDefaultSidePanelAiReadEnabled($0) }
                            )
                        )
                        .disabled(!viewModel.isSidePanelEnabled)

                        Text("關閉時，AI Agent 與本機 MCP 呼叫讀取 @sidepanel 將被 Rust 核心拒絕（ERR_SIDEPANEL_AI_DISABLED）。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(6)
                }

                GroupBox("狀態保留分頁休眠（記憶體壓力 ＋ 閒置自動休眠）") {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle(
                            "啟用自動分頁休眠（監聽 macOS 記憶體壓力與背景閒置）",
                            isOn: Binding(
                                get: { viewModel.isTabHibernationEnabled },
                                set: { viewModel.setTabHibernationEnabled($0) }
                            )
                        )

                        HStack {
                            Text("背景分頁閒置休眠門檻：\(viewModel.tabHibernationIdleMinutes) 分鐘（預設 15 分鐘）")
                                .font(.subheadline)
                            Spacer()
                            Stepper(
                                "",
                                value: Binding(
                                    get: { viewModel.tabHibernationIdleMinutes },
                                    set: { viewModel.setTabHibernationIdleMinutes($0) }
                                ),
                                in: SettingsViewModel.minHibernationIdleMinutes...SettingsViewModel.maxHibernationIdleMinutes
                            )
                            .labelsHidden()
                            .disabled(!viewModel.isTabHibernationEnabled)
                        }

                        Text("休眠前僅以 0600 權限保存捲動位置、縮圖與非敏感表單草稿（嚴格雙層剔除密碼、信用卡號、CVV 與 API Key），切回分頁於 300ms 內快速喚醒還原。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(6)
                }
            }
            .padding(8)
        }
    }

    // MARK: - Tab 3: Security & Expert Mode (Touch ID / System Password Gate)

    private var securityTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 10) {
                    Image(systemName: viewModel.isGuardRelaxed ? "exclamationmark.shield.fill" : "checkmark.shield.fill")
                        .font(.title2)
                        .foregroundStyle(viewModel.isGuardRelaxed ? .orange : .green)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(viewModel.isGuardRelaxed ? "GUARD RELAXED — Expert Mode Active" : "Safe-by-Default Protections Active")
                            .font(.headline)
                        Text("Relaxing any policy requires macOS Touch ID or system password. Relaxed policies auto-revert after 30 minutes and when closing browser windows by default.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if viewModel.isGuardRelaxed {
                        Button("Restore Safe Defaults") {
                            viewModel.restoreSafeDefaults()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(10)
                .background((viewModel.isGuardRelaxed ? Color.orange : Color.green).opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 8))

                if let status = viewModel.securityStatusMessage {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                if let error = viewModel.securityErrorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                GroupBox("Zero-AI Domain Protection") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("Block Zero-AI sensitive domains (Banking, Password Managers, Medical, Gov)", isOn: $viewModel.draftPolicy.zeroAiDomainsEnabled)

                        HStack {
                            TextField("Allowlist domain override (e.g. staging.bank.local)", text: $viewModel.newAllowlistDomain)
                                .textFieldStyle(.roundedBorder)
                            Button("Add") {
                                viewModel.addDraftAllowlistDomain()
                            }
                        }

                        if !viewModel.draftPolicy.userAllowlistDomains.isEmpty {
                            ForEach(viewModel.draftPolicy.userAllowlistDomains, id: \.self) { domain in
                                HStack {
                                    Text(domain)
                                        .font(.caption.monospaced())
                                    Spacer()
                                    Button("Remove", role: .destructive) {
                                        viewModel.removeDraftAllowlistDomain(domain)
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                        }
                    }
                    .padding(6)
                }

                GroupBox("Red-Tier Confirmation & Taint Tracking") {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("Red-Action Confirmation Policy", selection: $viewModel.draftPolicy.redActionPolicy) {
                            Text("Strict (Default)").tag(RedActionPolicy.strict)
                            Text("Critical Only (Payments & Deletion)").tag(RedActionPolicy.criticalOnly)
                            Text("Expert Auto-Approve (Audit Logged)").tag(RedActionPolicy.expertAutoApprove)
                        }

                        Toggle("Cross-Origin & Cross-Pane Taint Tracking", isOn: $viewModel.draftPolicy.crossPaneTaintTrackingEnabled)

                        HStack {
                            Text("Agent Step Budget: \(viewModel.draftPolicy.maxAgentSteps)")
                            Spacer()
                            Stepper(
                                "",
                                value: $viewModel.draftPolicy.maxAgentSteps,
                                in: SecurityPolicyConfig.minAgentSteps...SecurityPolicyConfig.maxExpertAgentSteps
                            )
                            .labelsHidden()
                        }
                    }
                    .padding(6)
                }

                GroupBox("Auto-Revert Safeguards (Default: 30 min & Window Close)") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle(
                            "Auto-revert to Safe-by-Default after 30 minutes",
                            isOn: Binding(
                                get: { viewModel.draftPolicy.autoRevertMinutes != nil },
                                set: { enabled in
                                    viewModel.draftPolicy.autoRevertMinutes = enabled
                                        ? SecurityPolicyConfig.defaultAutoRevertMinutes
                                        : nil
                                }
                            )
                        )

                        Toggle(
                            "Auto-revert to Safe-by-Default when closing a browser window",
                            isOn: $viewModel.draftPolicy.autoRevertOnWindowClose
                        )

                        Text("Hardware Esc takeover (< 100ms) and local append-only Audit Log remain permanently enforced and cannot be disabled.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(6)
                }

                HStack {
                    Spacer()
                    Button("Discard Changes") {
                        viewModel.refreshSecurityPolicy()
                    }
                    Button(viewModel.isAuthenticating ? "Authenticating…" : "Unlock with Touch ID & Apply") {
                        Task {
                            await viewModel.applySecurityPolicy()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.isAuthenticating)
                }
            }
            .padding(8)
        }
    }
}
