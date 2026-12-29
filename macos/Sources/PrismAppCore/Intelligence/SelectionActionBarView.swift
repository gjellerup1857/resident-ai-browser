import AppKit
import Combine
import Foundation
import PrismCoreService
import SwiftUI

// ============================================================================
// Project Prism for macOS — Selection Action Bar (Native Floating Capsule)
// ============================================================================
// Pure native AppKit non-activating floating NSPanel anchored above highlighted
// webpage text. Dispatches 4 quick actions through real `OraAIClient` streaming
// with strict Zero-AI 0-byte blocking, one-click copy, and handoff to Ora AI.

/// Built-in quick actions offered directly on highlighted webpage text.
public enum SelectionActionKind: String, CaseIterable, Identifiable, Sendable, Hashable {
    case translate
    case explainSimply
    case rewriteTone
    case extractTable

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .translate:
            return "翻譯"
        case .explainSimply:
            return "白話解釋"
        case .rewriteTone:
            return "語氣改寫"
        case .extractTable:
            return "抽取表格"
        }
    }

    public var symbolName: String {
        switch self {
        case .translate:
            return "character.book.closed"
        case .explainSimply:
            return "text.bubble"
        case .rewriteTone:
            return "pencil.line"
        case .extractTable:
            return "tablecells"
        }
    }

    public var systemInstruction: String {
        switch self {
        case .translate:
            return "你是專業雙語譯者。請將選取文字翻成自然流暢的繁體中文（若原文已是繁體中文，則翻成自然簡潔的英文）。僅輸出翻譯結果，不加多餘開場白。"
        case .explainSimply:
            return "請用淺顯易懂的繁體中文白話解釋這段文字的核心概念與專有名詞，保持 3 到 5 句以內，直接給重點。"
        case .rewriteTone:
            return "請保留原意，將這段文字改寫為簡潔、專業且易讀的語氣，直接輸出改寫後版本。"
        case .extractTable:
            return "請從這段文字抽取關鍵項目、數值、條件或步驟，整理成精簡的 Markdown 表格；若缺乏結構欄位，整理成兩欄「項目｜內容」表。"
        }
    }

    public func buildMessages(for context: PageTextSelectionContext) -> [OraAIMessage] {
        let clipped = String(context.selectedText.prefix(4_000))
        let pageMeta = context.title.isEmpty
            ? context.url
            : "\(context.title) (\(context.url))"
        return [
            OraAIMessage(role: .system, content: systemInstruction),
            OraAIMessage(
                role: .user,
                content: "來源頁面：\(pageMeta)\n\n選取文字：\n\(clipped)"
            ),
        ]
    }
}

/// Context captured when a user highlights text inside a browser viewport.
public struct PageTextSelectionContext: Equatable, Sendable {
    public let selectedText: String
    public let url: String
    public let title: String
    public let screenRect: CGRect
    public let targetID: String

    public init(
        selectedText: String,
        url: String,
        title: String = "",
        screenRect: CGRect = .zero,
        targetID: String = DualTargetConstants.activeTabTargetID
    ) {
        self.selectedText = selectedText
        self.url = url
        self.title = title
        self.screenRect = screenRect
        self.targetID = targetID
    }
}

/// Non-activating borderless native AppKit panel so hovering over selected text
/// never steals keyboard focus or clears the webpage's text selection.
@MainActor
public final class SelectionActionFloatingPanel: NSPanel {
    public init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }
}

/// RAII box owning an `NSEvent` local monitor safely across Swift 6 nonisolated `deinit`.
private final class EscapeKeyMonitorBox: @unchecked Sendable {
    private let token: Any

    init?(onEscape: @escaping @MainActor () -> Void) {
        guard let installed = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { event in
            if event.keyCode == 53 {
                Task { @MainActor in
                    onEscape()
                }
            }
            return event
        }) else {
            return nil
        }
        self.token = installed
    }

    deinit {
        NSEvent.removeMonitor(token)
    }
}

/// Coordinates presentation, positioning, Zero-AI enforcement, and real streaming
/// execution for the native Selection Action Bar.
@MainActor
public final class SelectionActionBarController: ObservableObject {
    public static let compactBarSize = NSSize(width: 348, height: 42)
    public static let expandedCardSize = NSSize(width: 396, height: 272)

    @Published public private(set) var context: PageTextSelectionContext?
    @Published public private(set) var isVisible: Bool = false
    @Published public private(set) var activeAction: SelectionActionKind?
    @Published public private(set) var isStreaming: Bool = false
    @Published public private(set) var streamedOutput: String = ""
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var copiedRecently: Bool = false

    /// Called when the user clicks "送入 Ora AI 續聊" with `(promptContext, assistantResult)`.
    public var onContinueInOraAI: (@MainActor (_ prompt: String, _ assistantResponse: String) -> Void)?

    /// Optional hook fired whenever the bar dismisses.
    public var onDismissed: (@MainActor () -> Void)?

    private let securityGate: IntelligenceSecurityGate
    private let dispatcher: IntelligenceLLMDispatcher
    private var panel: SelectionActionFloatingPanel?
    private var streamingTask: Task<String, Error>?
    private var copiedResetTask: Task<Void, Never>?
    private var escapeMonitor: EscapeKeyMonitorBox?

    public init(
        securityGate: IntelligenceSecurityGate = IntelligenceSecurityGate(),
        dispatcher: IntelligenceLLMDispatcher = IntelligenceLLMDispatcher()
    ) {
        self.securityGate = securityGate
        self.dispatcher = dispatcher
    }

    public convenience init(
        coreService: PrismCoreService,
        client: OraAIClient = OraAIClient(),
        configStore: OraAIConfigStore = .shared
    ) {
        self.init(
            securityGate: IntelligenceSecurityGate(coreService: coreService),
            dispatcher: IntelligenceLLMDispatcher(client: client, configStore: configStore)
        )
    }

    /// Presents the floating capsule bar above the selected text.
    /// Returns `false` and guarantees 0 bytes retained if the page is on a Zero-AI domain
    /// or the selection text is empty.
    @discardableResult
    public func present(for selection: PageTextSelectionContext, attachPanel: Bool = true) -> Bool {
        let trimmed = selection.selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            dismiss()
            return false
        }

        // Strict Zero-AI guard: never show action bar or retain selection bytes on sensitive domains.
        if securityGate.isZeroAiBlocked(url: selection.url) {
            dismiss()
            return false
        }

        cancelStreaming()
        context = PageTextSelectionContext(
            selectedText: trimmed,
            url: selection.url,
            title: selection.title,
            screenRect: selection.screenRect,
            targetID: selection.targetID
        )
        activeAction = nil
        streamedOutput = ""
        errorMessage = nil
        copiedRecently = false
        isVisible = true

        if attachPanel {
            ensurePanelAndPosition(size: Self.compactBarSize, anchorRect: selection.screenRect)
            installEscapeMonitorIfNeeded()
        }
        return true
    }

    /// Runs one of the 4 quick actions through real `OraAIClient` streaming.
    @discardableResult
    public func performAction(_ action: SelectionActionKind) async throws -> String {
        guard let currentContext = context else {
            throw IntelligenceError.emptyInput("尚未選取任何文字。")
        }

        // Re-verify Zero-AI policy at execution time (0 bytes transmitted on sensitive pages).
        do {
            try securityGate.assertAllowed(url: currentContext.url)
        } catch {
            errorMessage = error.localizedDescription
            throw error
        }

        cancelStreaming()
        activeAction = action
        isStreaming = true
        streamedOutput = ""
        errorMessage = nil
        copiedRecently = false
        resizePanelIfAttached(to: Self.expandedCardSize)

        let messages = action.buildMessages(for: currentContext)
        let stream: AsyncThrowingStream<OraAIStreamDelta, Error>
        do {
            stream = try dispatcher.stream(messages: messages, temperature: 0.3, maxTokens: 1024)
        } catch {
            isStreaming = false
            errorMessage = error.localizedDescription
            throw error
        }

        let runTask = Task<String, Error> { @MainActor [weak self] in
            guard let self else { throw OraAIClientError.cancelled }
            var buffer = ""
            for try await delta in stream {
                try Task.checkCancellation()
                if !delta.text.isEmpty {
                    buffer.append(delta.text)
                    self.streamedOutput = buffer
                }
            }
            return buffer
        }
        streamingTask = runTask

        defer {
            isStreaming = false
            streamingTask = nil
        }

        do {
            let finalText = try await runTask.value
            streamedOutput = finalText
            return finalText
        } catch is CancellationError {
            errorMessage = OraAIClientError.cancelled.localizedDescription
            throw OraAIClientError.cancelled
        } catch {
            errorMessage = error.localizedDescription
            throw error
        }
    }

    /// Triggers an action from SwiftUI button tap without blocking the main runloop.
    public func triggerAction(_ action: SelectionActionKind) {
        Task { @MainActor [weak self] in
            _ = try? await self?.performAction(action)
        }
    }

    /// Cancels an active streaming request immediately.
    public func cancelStreaming() {
        streamingTask?.cancel()
        streamingTask = nil
        isStreaming = false
    }

    /// Dismisses the floating panel and wipes transient selection content from memory.
    public func dismiss() {
        cancelStreaming()
        copiedResetTask?.cancel()
        copiedResetTask = nil
        removeEscapeMonitor()
        panel?.orderOut(nil)
        isVisible = false
        context = nil
        activeAction = nil
        streamedOutput = ""
        errorMessage = nil
        copiedRecently = false
        onDismissed?()
    }

    /// Dismisses only the error banner while keeping the action bar open.
    public func dismissError() {
        errorMessage = nil
    }

    /// Copies the current streamed result to `NSPasteboard.general`.
    @discardableResult
    public func copyResultToPasteboard() -> Bool {
        let content = streamedOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let ok = pasteboard.setString(content, forType: .string)
        if ok {
            copiedRecently = true
            copiedResetTask?.cancel()
            copiedResetTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                self?.copiedRecently = false
            }
        }
        return ok
    }

    /// Hands off the selected excerpt and current result to Ora AI sidebar for follow-up chat.
    @discardableResult
    public func continueInOraAI() -> Bool {
        guard let currentContext = context, let action = activeAction else { return false }
        let result = streamedOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { return false }
        let prompt = "[\(action.title)] \(currentContext.selectedText)"
        onContinueInOraAI?(prompt, result)
        dismiss()
        return true
    }

    /// Exposes the managed floating panel for AppKit inspection and unit testing.
    public var floatingPanel: SelectionActionFloatingPanel? {
        panel
    }

    /// Computes a screen-clamped origin anchored 8pt above the selection rect (flipping below
    /// if the top of the screen does not have enough clearance).
    public static func computeAnchorOrigin(
        for selectionRect: CGRect,
        panelSize: NSSize,
        visibleFrame: CGRect
    ) -> CGPoint {
        let gap: CGFloat = 8
        let margin: CGFloat = 10
        var originX = selectionRect.midX - (panelSize.width / 2.0)
        var originY = selectionRect.maxY + gap

        if originY + panelSize.height > visibleFrame.maxY - margin {
            originY = selectionRect.minY - panelSize.height - gap
        }

        let minX = visibleFrame.minX + margin
        let maxX = max(minX, visibleFrame.maxX - panelSize.width - margin)
        originX = min(max(originX, minX), maxX)

        let minY = visibleFrame.minY + margin
        let maxY = max(minY, visibleFrame.maxY - panelSize.height - margin)
        originY = min(max(originY, minY), maxY)

        return CGPoint(x: floor(originX), y: floor(originY))
    }

    // MARK: - Private Panel Management

    private func ensurePanelAndPosition(size: NSSize, anchorRect: CGRect) {
        let targetScreen = NSScreen.screens.first(where: { $0.frame.intersects(anchorRect) })
            ?? NSScreen.main
        let visibleFrame = targetScreen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = Self.computeAnchorOrigin(
            for: anchorRect,
            panelSize: size,
            visibleFrame: visibleFrame
        )
        let frame = NSRect(origin: origin, size: size)

        if let existing = panel {
            existing.setFrame(frame, display: true)
            existing.orderFrontRegardless()
            return
        }

        let created = SelectionActionFloatingPanel(contentRect: frame)
        let hostingView = IntelligenceSafeHostingView(
            rootView: SelectionActionBarView(controller: self)
        )
        hostingView.frame = NSRect(origin: .zero, size: size)
        hostingView.autoresizingMask = [.width, .height]
        created.contentView = hostingView
        created.orderFrontRegardless()
        panel = created
    }

    private func resizePanelIfAttached(to size: NSSize) {
        guard let panel, let currentContext = context else { return }
        let targetScreen = NSScreen.screens.first(where: { $0.frame.intersects(currentContext.screenRect) })
            ?? NSScreen.main
        let visibleFrame = targetScreen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = Self.computeAnchorOrigin(
            for: currentContext.screenRect,
            panelSize: size,
            visibleFrame: visibleFrame
        )
        panel.setFrame(NSRect(origin: origin, size: size), display: true, animate: false)
    }

    private func installEscapeMonitorIfNeeded() {
        guard escapeMonitor == nil else { return }
        escapeMonitor = EscapeKeyMonitorBox { [weak self] in
            self?.dismiss()
        }
    }

    private func removeEscapeMonitor() {
        escapeMonitor = nil
    }
}

/// Compact native dark/light capsule bar with expandable streaming result card.
public struct SelectionActionBarView: View {
    @ObservedObject private var controller: SelectionActionBarController
    @Environment(\.colorScheme) private var colorScheme

    @MainActor
    public init(controller: SelectionActionBarController) {
        self.controller = controller
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            capsuleToolbar

            if controller.activeAction != nil || controller.errorMessage != nil {
                resultCard
            }
        }
        .padding(4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var capsuleToolbar: some View {
        HStack(spacing: 4) {
            ForEach(SelectionActionKind.allCases) { action in
                let isSelected = controller.activeAction == action
                Button {
                    controller.triggerAction(action)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: action.symbolName)
                            .font(.system(size: 11, weight: .medium))
                        Text(action.title)
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        isSelected
                            ? Color.accentColor.opacity(0.22)
                            : Color.clear,
                        in: Capsule()
                    )
                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                }
                .buttonStyle(.plain)
            }

            Divider()
                .frame(height: 16)
                .padding(.horizontal, 2)

            Button {
                controller.dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help("關閉")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(capsuleBackground)
        .overlay(
            Capsule()
                .strokeBorder(borderColor, lineWidth: 0.75)
        )
    }

    private var resultCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if let action = controller.activeAction {
                    Image(systemName: action.symbolName)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(action.title)
                        .font(.caption.weight(.semibold))
                }
                Spacer()
                if controller.isStreaming {
                    ProgressView()
                        .controlSize(.mini)
                    Button("停止") {
                        controller.cancelStreaming()
                    }
                    .font(.caption2)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }

            if let errorMessage = controller.errorMessage {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text(errorMessage)
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button {
                        controller.dismissError()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(8)
                .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
            }

            if !controller.streamedOutput.isEmpty {
                ScrollView {
                    Text(controller.streamedOutput)
                        .font(.system(size: 12))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 148)

                HStack(spacing: 8) {
                    Button {
                        _ = controller.copyResultToPasteboard()
                    } label: {
                        Label(
                            controller.copiedRecently ? "已複製" : "複製",
                            systemImage: controller.copiedRecently ? "checkmark" : "doc.on.doc"
                        )
                        .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        _ = controller.continueInOraAI()
                    } label: {
                        Label("送入 Ora AI 續聊", systemImage: "arrow.right.circle")
                            .font(.caption)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Spacer()
                }
            } else if controller.isStreaming {
                Text("生成中...")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(borderColor, lineWidth: 0.75)
        )
    }

    private var capsuleBackground: some View {
        Capsule()
            .fill(
                colorScheme == .dark
                    ? Color(red: 0.13, green: 0.14, blue: 0.17).opacity(0.96)
                    : Color(red: 0.98, green: 0.98, blue: 0.99).opacity(0.97)
            )
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 10)
            .fill(
                colorScheme == .dark
                    ? Color(red: 0.12, green: 0.13, blue: 0.16).opacity(0.97)
                    : Color(red: 0.99, green: 0.99, blue: 1.0).opacity(0.98)
            )
    }

    private var borderColor: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.14)
            : Color.black.opacity(0.12)
    }
}
