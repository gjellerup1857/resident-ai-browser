import AppKit
import SwiftUI

// ============================================================================
// Project Prism for macOS — Multi-AI Tab Relay Side Panel View
// ============================================================================
// Native SwiftUI control panel + non-expanding AppKit hosting wrapper for
// selecting open web AI tabs, configuring relay modes/guardrails, approving
// step-by-step turns, and exporting unified transcripts.

private final class MultiAiRelayUnconstrainedHostingView<Content: View>: NSHostingView<Content> {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override var fittingSize: NSSize {
        bounds.size
    }
}

/// Non-expanding AppKit container for embedding `MultiAiRelayPanelView` inside the Side Panel Rail.
@MainActor
public final class MultiAiRelayHostingView: NSView {
    private let hostingView: MultiAiRelayUnconstrainedHostingView<MultiAiRelayPanelView>

    public var hasEmptyHostingSizingOptions: Bool {
        hostingView.sizingOptions.isEmpty
    }

    public init(
        engine: MultiAiRelayEngine,
        transport: MultiAiRelayTabTransport,
        onSendSummaryToOra: ((String) -> Void)? = nil
    ) {
        let rootView = MultiAiRelayPanelView(
            engine: engine,
            transport: transport,
            onSendSummaryToOra: onSendSummaryToOra
        )
        let hosting = MultiAiRelayUnconstrainedHostingView(rootView: rootView)
        hosting.sizingOptions = []
        hosting.translatesAutoresizingMaskIntoConstraints = false
        hosting.wantsLayer = true
        hosting.layer?.masksToBounds = true
        hosting.setContentHuggingPriority(.init(1), for: .horizontal)
        hosting.setContentHuggingPriority(.init(1), for: .vertical)
        hosting.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        hosting.setContentCompressionResistancePriority(.init(1), for: .vertical)
        self.hostingView = hosting

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = true
        setContentHuggingPriority(.init(1), for: .horizontal)
        setContentHuggingPriority(.init(1), for: .vertical)
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        setContentCompressionResistancePriority(.init(1), for: .vertical)

        addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: trailingAnchor),
            hosting.topAnchor.constraint(equalTo: topAnchor),
            hosting.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }
}

/// SwiftUI Side Panel view for orchestrating Multi-AI Tab Relay sessions.
public struct MultiAiRelayPanelView: View {
    @ObservedObject private var engine: MultiAiRelayEngine
    private let transport: MultiAiRelayTabTransport
    private let onSendSummaryToOra: ((String) -> Void)?

    @State private var availableTabs: [RelayTabInspectionSnapshot] = []
    @State private var selectedTargetIDs: [String] = []
    @State private var editedApprovalText: String = ""
    @State private var statusBanner: String?

    public init(
        engine: MultiAiRelayEngine,
        transport: MultiAiRelayTabTransport,
        onSendSummaryToOra: ((String) -> Void)? = nil
    ) {
        self.engine = engine
        self.transport = transport
        self.onSendSummaryToOra = onSendSummaryToOra
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        participantsSection
                        configurationSection
                        if case .awaitingHumanApproval(let pending) = engine.state {
                            approvalCard(pending)
                        }
                        transcriptSection
                        Color.clear
                            .frame(height: 1)
                            .id("relay-transcript-bottom")
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                }
                .onChange(of: engine.transcript.count) { _, _ in
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo("relay-transcript-bottom", anchor: .bottom)
                    }
                }
                .onChange(of: engine.liveStreamingPreview?.partialText) { _, newText in
                    guard newText != nil else { return }
                    proxy.scrollTo("relay-transcript-bottom", anchor: .bottom)
                }
            }
            Divider()
            footerControls
        }
        .padding(.vertical, 10)
        .task {
            await refreshAvailableTabs()
        }
    }

    private var headerSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("多 AI 跨分頁互聊（Relay）")
                    .font(.headline)
                Text(stateSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task { await refreshAvailableTabs() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("重新掃描已開啟的網頁 AI 分頁")
            .disabled(engine.state.isActive)
        }
        .padding(.horizontal, 12)
    }

    private var participantsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("1. 選擇參與分頁（2–5 個）")
                .font(.subheadline.weight(.semibold))
            if availableTabs.isEmpty {
                Text("目前尚無可用的非無痕分頁，請先開啟 Gemini、ChatGPT、DeepSeek、Claude 或 Muse 網頁分頁。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(availableTabs, id: \.targetID) { tab in
                    let isSelected = selectedTargetIDs.contains(tab.targetID)
                    let provider = engine.adapterRegistry.detectProvider(forURL: tab.url)
                    HStack(spacing: 8) {
                        Button {
                            toggleSelection(tab.targetID)
                        } label: {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(engine.state.isActive)

                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 4) {
                                Text(tab.title.isEmpty ? tab.url : tab.title)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                if tab.targetID == "@sidepanel" {
                                    Text("側邊欄")
                                        .font(.system(size: 9, weight: .semibold))
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Color.accentColor.opacity(0.18))
                                        .foregroundStyle(Color.accentColor)
                                        .clipShape(Capsule())
                                }
                            }
                            Text(provider.displayName)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private var configurationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("2. 模式與安全護欄")
                .font(.subheadline.weight(.semibold))

            Picker("模式", selection: $engine.mode) {
                ForEach(MultiAiRelayMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .disabled(engine.state.isActive)

            Stepper(
                "最大輪數：\(engine.guardrails.maxRounds) 輪",
                value: $engine.guardrails.maxRounds,
                in: 1...MultiAiRelayGuardrails.hardMaxRounds
            )
            .disabled(engine.state.isActive)

            Toggle("背景靜默轉發（不切換分頁、不搶焦點）", isOn: $engine.guardrails.silentBackgroundMode)
                .disabled(engine.state.isActive)
            Text("AI 在背景分頁自動收發訊息，轉發內容直接即時呈現於下方側邊欄，不影響您瀏覽其他分頁。")
                .font(.caption2)
                .foregroundStyle(.secondary)

            Toggle("每輪轉發前人工確認", isOn: $engine.guardrails.requireHumanApprovalPerTurn)
                .disabled(engine.state.isActive)

            TextField("輸入初始討論主題或第一則提問…", text: $engine.initialPrompt, axis: .vertical)
                .lineLimit(2...4)
                .textFieldStyle(.roundedBorder)
                .disabled(engine.state.isActive)

            if let statusBanner {
                Text(statusBanner)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func approvalCard(_ pending: MultiAiRelayPendingApproval) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("等待人工核准（Round \(pending.round)）")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            Text("從「\(pending.fromParticipant.displayName)」轉發給「\(pending.toParticipant.displayName)」")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: Binding(
                get: { editedApprovalText.isEmpty ? pending.proposedPayload : editedApprovalText },
                set: { editedApprovalText = $0 }
            ))
            .font(.caption.monospaced())
            .frame(minHeight: 80, maxHeight: 140)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))

            HStack {
                Button("核准並送出") {
                    let override = editedApprovalText.isEmpty ? nil : editedApprovalText
                    editedApprovalText = ""
                    engine.approvePendingForward(editedText: override)
                }
                .buttonStyle(.borderedProminent)

                Button("取消並停止") {
                    editedApprovalText = ""
                    engine.rejectPendingForward()
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var transcriptSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("3. 即時對話紀錄（\(engine.transcript.count)）")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !engine.transcript.isEmpty {
                    Button("複製 Markdown") {
                        let md = engine.exportTranscriptMarkdown()
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(md, forType: .string)
                        statusBanner = "已複製完整對話紀錄至剪貼簿。"
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                }
            }

            if engine.transcript.isEmpty && engine.liveStreamingPreview == nil {
                Text("啟動後將即時在此側邊欄顯示各網頁 AI 的轉發對話與串流回覆。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(engine.transcript) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            Text("R\(entry.round) · \(entry.senderDisplayName)")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            if let receiver = entry.receiverDisplayName {
                                Image(systemName: "arrow.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                Text(receiver)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(entry.messageText, forType: .string)
                                statusBanner = "已複製 R\(entry.round) \(entry.senderDisplayName) 的回覆。"
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.system(size: 10))
                            }
                            .buttonStyle(.borderless)
                            .help("複製此則回覆")
                            Text("\(entry.durationMs) ms")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Text(entry.messageText)
                            .font(.caption)
                            .textSelection(.enabled)
                    }
                    .padding(8)
                    .background(Color.secondary.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }

                if let live = engine.liveStreamingPreview {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("R\(live.round) · \(live.senderDisplayName)")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            if let receiver = live.receiverDisplayName {
                                Text("➔ \(receiver)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text(live.isStreaming ? "生成中" : "確認穩定中")
                                .font(.caption2)
                                .foregroundStyle(Color.accentColor)
                        }
                        Text(live.partialText)
                            .font(.caption)
                            .textSelection(.enabled)
                    }
                    .padding(8)
                    .background(Color.accentColor.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.accentColor.opacity(0.28), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    private var footerControls: some View {
        HStack(spacing: 8) {
            if engine.state.isActive {
                Button("立即停止") {
                    engine.emergencyStop()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)

                if case .paused = engine.state {
                    Button("繼續") { engine.resume() }
                        .buttonStyle(.bordered)
                } else if case .running = engine.state {
                    Button("暫停") { engine.pause() }
                        .buttonStyle(.bordered)
                }
            } else {
                Button("開始自動互聊") {
                    startRelay()
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedTargetIDs.count < MultiAiRelayEngine.minParticipants || engine.initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if !engine.transcript.isEmpty, let onSendSummaryToOra {
                    Button("交給 Ora AI 統整") {
                        onSendSummaryToOra(engine.exportTranscriptMarkdown())
                    }
                    .buttonStyle(.bordered)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 12)
    }

    private var stateSubtitle: String {
        switch engine.state {
        case .idle:
            return "就緒 · 零 API Key 跨分頁編排"
        case .validating:
            return "正在檢查分頁來源與 Zero-AI 安全策略…"
        case .running(let round, _, let phase):
            return "Round \(round) · \(phase)"
        case .awaitingHumanApproval(let pending):
            return "Round \(pending.round) · 等待人工核准轉發"
        case .paused(let round):
            return "已於 Round \(round) 暫停"
        case .completed(let total):
            return "已完成全部 \(total) 輪對話"
        case .stopped:
            return "已手動中止"
        case .failed(let reason):
            return "中止：\(reason)"
        }
    }

    private func toggleSelection(_ targetID: String) {
        if let idx = selectedTargetIDs.firstIndex(of: targetID) {
            selectedTargetIDs.remove(at: idx)
        } else if selectedTargetIDs.count < MultiAiRelayEngine.maxParticipants {
            selectedTargetIDs.append(targetID)
        }
    }

    private func refreshAvailableTabs() async {
        do {
            availableTabs = try await transport.listAvailableTabs()
            let validIDs = Set(availableTabs.map(\.targetID))
            selectedTargetIDs = selectedTargetIDs.filter { validIDs.contains($0) }
        } catch {
            statusBanner = error.localizedDescription
        }
    }

    private func startRelay() {
        statusBanner = nil
        let selectedParticipants: [MultiAiRelayParticipant] = selectedTargetIDs.compactMap { targetID in
            guard let tab = availableTabs.first(where: { $0.targetID == targetID }),
                  let origin = MultiAiRelayEngine.canonicalOrigin(for: tab.url)
            else {
                return nil
            }
            let provider = engine.adapterRegistry.detectProvider(forURL: tab.url)
            return MultiAiRelayParticipant(
                targetID: tab.targetID,
                displayName: tab.title.isEmpty ? provider.displayName : tab.title,
                provider: provider,
                allowedOrigin: origin
            )
        }
        engine.startInBackground(
            participants: selectedParticipants,
            initialPrompt: engine.initialPrompt,
            mode: engine.mode,
            guardrails: engine.guardrails,
            transport: transport
        )
    }
}

/// Native AppKit popover controller anchoring `MultiAiRelayHostingView` to the unified toolbar button.
@MainActor
public final class MultiAiRelayPopoverController: NSObject, NSPopoverDelegate {
    private let popover = NSPopover()
    public var onVisibilityChanged: ((Bool) -> Void)?

    public var isShown: Bool {
        popover.isShown
    }

    public override init() {
        super.init()
        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: 420, height: 560)
        popover.delegate = self
    }

    public func toggle(
        relativeTo anchorView: NSView,
        engine: MultiAiRelayEngine,
        transport: MultiAiRelayTabTransport,
        onSendSummaryToOra: ((String) -> Void)? = nil
    ) {
        if popover.isShown {
            close()
            return
        }

        let hostView = MultiAiRelayHostingView(
            engine: engine,
            transport: transport,
            onSendSummaryToOra: onSendSummaryToOra
        )
        let viewController = NSViewController()
        viewController.view = hostView
        popover.contentViewController = viewController
        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .minY)
        onVisibilityChanged?(true)
    }

    public func close() {
        if popover.isShown {
            popover.performClose(nil)
        }
        onVisibilityChanged?(false)
    }

    public func popoverDidClose(_ notification: Notification) {
        onVisibilityChanged?(false)
    }
}
