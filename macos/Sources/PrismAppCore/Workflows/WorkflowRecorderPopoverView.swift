import AppKit
import PrismCoreService
import SwiftUI

// ============================================================================
// Project Prism for macOS — Watch-Me-Once & Web-to-MCP Native Popover UI
// ============================================================================
// Pure native SwiftUI + AppKit `NSPopover` controller for:
// 1. Starting / stopping Watch-Me-Once recording with live step timeline & parameterization.
// 2. Previewing compiled `prism-dsl` scripts & running one-click safe replay / Esc stop.
// 3. Publishing verified scripts as zero-code custom MCP tools (`WebToMcpToolRegistry`)
//    and managing / invoking published tools.
//
// UX & macOS IME invariants:
// - All text fields use `NativeIMETextField` for seamless Taiwan Bopomofo / CJK IME input.
// - No stuck success banners; errors always provide an explicit `×` dismiss button.
// - Embedded hosting views enforce `sizingOptions = []` + `noIntrinsicMetric`.

// MARK: - Integration Callbacks

/// Decoupled callbacks allowing `BrowserWindowController` to attach/detach page DOM recording hooks
/// and execute recorded actions safely on the live CEF tab with native Red-Tier confirmation.
public struct WorkflowRecorderActions {
    public var onStartRecording: (() -> Void)?
    public var onStopRecording: (() -> Void)?
    public var onCurrentPageURL: (() -> String?)?
    public var onDidPublishTool: ((CustomMcpToolDefinition) -> Void)?
    public var onDidCompleteReplay: ((WorkflowReplayOutcome) -> Void)?
    public var onExecuteLiveAction: (@MainActor (RecordedBrowserAction) async throws -> String)?
    public var onRequestRedActionApproval: (@MainActor (RecordedBrowserAction) async -> Bool)?

    public init(
        onStartRecording: (() -> Void)? = nil,
        onStopRecording: (() -> Void)? = nil,
        onCurrentPageURL: (() -> String?)? = nil,
        onDidPublishTool: ((CustomMcpToolDefinition) -> Void)? = nil,
        onDidCompleteReplay: ((WorkflowReplayOutcome) -> Void)? = nil,
        onExecuteLiveAction: (@MainActor (RecordedBrowserAction) async throws -> String)? = nil,
        onRequestRedActionApproval: (@MainActor (RecordedBrowserAction) async -> Bool)? = nil
    ) {
        self.onStartRecording = onStartRecording
        self.onStopRecording = onStopRecording
        self.onCurrentPageURL = onCurrentPageURL
        self.onDidPublishTool = onDidPublishTool
        self.onDidCompleteReplay = onDidCompleteReplay
        self.onExecuteLiveAction = onExecuteLiveAction
        self.onRequestRedActionApproval = onRequestRedActionApproval
    }
}

// MARK: - AppKit NSPopover Controller

/// Pure native AppKit `NSPopover` controller presenting `WorkflowRecorderPopoverView`.
@MainActor
public final class WorkflowRecorderPopoverController: NSObject, NSPopoverDelegate {
    public static let popoverWidth: CGFloat = 372
    public static let popoverHeight: CGFloat = 468

    public var onWillPresent: (() -> Void)?
    public var onDidClose: (() -> Void)?

    private let popover: NSPopover
    private var hostingController: NSHostingController<WorkflowRecorderPopoverView>?
    private weak var anchorWindow: NSWindow?

    public var isShown: Bool {
        popover.isShown
    }

    public override init() {
        self.popover = NSPopover()
        super.init()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
    }

    /// Toggles the Workflow Recorder popover anchored to a toolbar button.
    public func toggle(
        relativeTo positioningView: NSView,
        preferredEdge: NSRectEdge = .minY,
        recorder: ActionRecorderEngine,
        registry: WebToMcpToolRegistry = .shared,
        coreService: PrismCoreService? = nil,
        actions: WorkflowRecorderActions = WorkflowRecorderActions()
    ) {
        if popover.isShown {
            close()
        } else {
            present(
                relativeTo: positioningView.bounds,
                of: positioningView,
                preferredEdge: preferredEdge,
                recorder: recorder,
                registry: registry,
                coreService: coreService,
                actions: actions
            )
        }
    }

    /// Presents the Workflow Recorder popover, releasing CEF focus and promoting the popover window to key
    /// so macOS Taiwan Bopomofo / CJK IME attaches cleanly to every `NativeIMETextField`.
    public func present(
        relativeTo positioningRect: NSRect,
        of positioningView: NSView,
        preferredEdge: NSRectEdge = .minY,
        recorder: ActionRecorderEngine,
        registry: WebToMcpToolRegistry = .shared,
        coreService: PrismCoreService? = nil,
        actions: WorkflowRecorderActions = WorkflowRecorderActions()
    ) {
        let hostWindow = positioningView.window
        anchorWindow = hostWindow

        onWillPresent?()
        hostWindow?.makeFirstResponder(nil)
        NotificationCenter.default.post(
            name: .prismPopoverWillPresentTextInput,
            object: hostWindow
        )

        let rootView = WorkflowRecorderPopoverView(
            recorder: recorder,
            registry: registry,
            coreService: coreService,
            actions: actions,
            onRequestClose: { [weak self] in
                self?.close()
            }
        )

        let controller = NSHostingController(rootView: rootView)
        if #available(macOS 13.0, *) {
            controller.sizingOptions = .preferredContentSize
        }
        hostingController = controller
        popover.contentViewController = controller
        popover.contentSize = NSSize(width: Self.popoverWidth, height: Self.popoverHeight)

        popover.show(
            relativeTo: positioningRect,
            of: positioningView,
            preferredEdge: preferredEdge
        )
        NativeIMETextField.promotePopoverWindowToKey(popover: popover, anchorWindow: hostWindow)
    }

    public func close() {
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    public func popoverDidShow(_ notification: Notification) {
        NativeIMETextField.promotePopoverWindowToKey(popover: popover, anchorWindow: anchorWindow)
    }

    public func popoverDidClose(_ notification: Notification) {
        let hostWindow = anchorWindow
        anchorWindow = nil
        NotificationCenter.default.post(
            name: .prismPopoverDidCloseTextInput,
            object: hostWindow
        )
        onDidClose?()
    }
}

// MARK: - Safe Embedded AppKit Hosting View (Non-Resizing `sizingOptions = []`)

/// Unconstrained inner `NSHostingView` subclass ensuring SwiftUI intrinsic/minimum sizing
/// never inflates enclosing `NSWindow` height (mirrors `OraAIUnconstrainedHostingView`).
private final class WorkflowRecorderUnconstrainedHostingView<Content: View>: NSHostingView<Content> {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }
}

/// Non-expanding AppKit container for embedding `WorkflowRecorderPopoverView` inside a panel or settings tab
/// without altering the enclosing browser window's minimum or intrinsic height.
@MainActor
public final class WorkflowRecorderHostingView: NSView {
    private let hostingView: WorkflowRecorderUnconstrainedHostingView<WorkflowRecorderPopoverView>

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

    public init(
        recorder: ActionRecorderEngine,
        registry: WebToMcpToolRegistry = .shared,
        coreService: PrismCoreService? = nil,
        actions: WorkflowRecorderActions = WorkflowRecorderActions()
    ) {
        let view = WorkflowRecorderPopoverView(
            recorder: recorder,
            registry: registry,
            coreService: coreService,
            actions: actions,
            onRequestClose: {}
        )
        self.hostingView = WorkflowRecorderUnconstrainedHostingView(rootView: view)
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

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}

// MARK: - View Routing & Palette

private enum WorkflowPopoverTab: String, CaseIterable, Identifiable {
    case record
    case publish
    case tools

    var id: String { rawValue }

    var title: String {
        switch self {
        case .record: return "錄製流程"
        case .publish: return "發佈工具"
        case .tools: return "已發佈"
        }
    }
}

private struct WorkflowPopoverPalette {
    let colorScheme: ColorScheme

    var isDark: Bool { colorScheme == .dark }

    var background: Color {
        isDark ? Color(workflowHex: 0x1E1F24) : Color(workflowHex: 0xFFFFFF)
    }

    var cardFill: Color {
        isDark ? Color(workflowHex: 0x262830) : Color(workflowHex: 0xF5F6FA)
    }

    var codeFill: Color {
        isDark ? Color(workflowHex: 0x141519) : Color(workflowHex: 0xF0F2F7)
    }

    var fieldFill: Color {
        isDark ? Color(workflowHex: 0x15161A) : Color(workflowHex: 0xFFFFFF)
    }

    var border: Color {
        isDark ? Color(workflowHex: 0x32343D) : Color(workflowHex: 0xD8DCE6)
    }

    var divider: Color {
        isDark ? Color(workflowHex: 0x2E3038) : Color(workflowHex: 0xE6E9F0)
    }

    var primaryText: Color {
        isDark ? Color.white.opacity(0.93) : Color(workflowHex: 0x1B1D24)
    }

    var secondaryText: Color {
        isDark ? Color(workflowHex: 0x9599A8) : Color(workflowHex: 0x676D7C)
    }

    var accentPurple: Color {
        Color(workflowHex: 0x737ADE)
    }

    var recordRed: Color {
        Color(workflowHex: 0xE5484D)
    }

    var successGreen: Color {
        Color(workflowHex: 0x2FBF71)
    }
}

// MARK: - SwiftUI Workflow Recorder Popover View

/// Pure native SwiftUI view for Watch-Me-Once recording, `prism-dsl` preview/replay,
/// and Zero-Code Web-to-MCP tool registration and management.
@MainActor
public struct WorkflowRecorderPopoverView: View {
    @ObservedObject public var recorder: ActionRecorderEngine
    @ObservedObject public var registry: WebToMcpToolRegistry
    public let coreService: PrismCoreService?
    public let actions: WorkflowRecorderActions
    public let onRequestClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedTab: WorkflowPopoverTab = .record
    @State private var errorMessage: String?

    // Parameter binding editor
    @State private var editingParamActionID: UUID?
    @State private var draftParamName: String = ""
    @State private var draftParamDescription: String = ""

    // Publish form fields
    @State private var draftToolName: String = ""
    @State private var draftToolDescription: String = ""
    @State private var didJustPublish: Bool = false

    // Replay & DSL preview state
    @State private var showTemplateDsl: Bool = true
    @State private var didJustReplay: Bool = false
    @State private var expandedToolName: String?
    @State private var toolRunArguments: [String: String] = [:]

    private var palette: WorkflowPopoverPalette {
        WorkflowPopoverPalette(colorScheme: colorScheme)
    }

    public init(
        recorder: ActionRecorderEngine,
        registry: WebToMcpToolRegistry = .shared,
        coreService: PrismCoreService? = nil,
        actions: WorkflowRecorderActions = WorkflowRecorderActions(),
        onRequestClose: @escaping () -> Void = {}
    ) {
        self.recorder = recorder
        self.registry = registry
        self.coreService = coreService
        self.actions = actions
        self.onRequestClose = onRequestClose
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            sectionDivider

            if let errorMessage {
                dismissibleErrorBanner(errorMessage)
            }

            Group {
                switch selectedTab {
                case .record:
                    recordAndPreviewTab
                case .publish:
                    publishToolTab
                case .tools:
                    publishedToolsTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(
            minWidth: WorkflowRecorderPopoverController.popoverWidth,
            maxWidth: .infinity,
            minHeight: 340,
            maxHeight: .infinity
        )
        .background(palette.background)
    }

    // MARK: - Top Header & Tab Switcher

    private var headerBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(recorder.isRecording ? palette.recordRed : palette.accentPurple)
                    .frame(width: 8, height: 8)

                Text("操作錄製與工具")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(palette.primaryText)

                Spacer()

                Text("\(recorder.recordedActions.count)/\(ActionRecorderEngine.defaultMaxSteps) 步")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(palette.secondaryText)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(palette.cardFill)
                    .clipShape(Capsule())
            }

            HStack(spacing: 4) {
                ForEach(WorkflowPopoverTab.allCases) { tab in
                    let isSelected = selectedTab == tab
                    let label = (tab == .tools && !registry.tools.isEmpty)
                        ? "\(tab.title) (\(registry.tools.count))"
                        : tab.title
                    Button {
                        errorMessage = nil
                        if tab == .publish {
                            compileForPreviewIfNeeded()
                        }
                        selectedTab = tab
                    } label: {
                        Text(label)
                            .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? Color.white : palette.secondaryText)
                            .frame(maxWidth: .infinity)
                            .frame(height: 24)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isSelected ? palette.accentPurple : Color.clear)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(palette.cardFill)
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func dismissibleErrorBanner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(palette.recordRed)
                .padding(.top, 1)

            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(palette.primaryText)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                errorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.secondaryText)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(palette.recordRed.opacity(0.12))
        .overlay(
            Rectangle()
                .fill(palette.recordRed.opacity(0.28))
                .frame(height: 1),
            alignment: .bottom
        )
    }

    // MARK: - Tab 1: Record, Parameterize & Preview DSL

    private var recordAndPreviewTab: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    toggleRecording()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: recorder.isRecording ? "stop.fill" : "record.circle")
                            .font(.system(size: 12, weight: .semibold))
                        Text(recorder.isRecording ? "停止錄製" : "開始錄製")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 29)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(recorder.isRecording ? palette.recordRed : palette.accentPurple)
                    )
                }
                .buttonStyle(.plain)

                Button {
                    compileForPreviewIfNeeded()
                } label: {
                    Text("產生腳本")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.primaryText)
                        .padding(.horizontal, 10)
                        .frame(height: 29)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(palette.cardFill)
                        )
                }
                .buttonStyle(.plain)
                .disabled(recorder.recordedActions.isEmpty)

                Button {
                    errorMessage = nil
                    editingParamActionID = nil
                    recorder.reset()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.secondaryText)
                        .frame(width: 29, height: 29)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(palette.cardFill)
                        )
                }
                .buttonStyle(.plain)
                .disabled(recorder.recordedActions.isEmpty && !recorder.isRecording)
                .help("清空錄製步驟")
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 8) {
                    if recorder.recordedActions.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "hand.tap")
                                .font(.system(size: 20, weight: .light))
                                .foregroundStyle(palette.secondaryText)
                            Text(recorder.isRecording ? "請在網頁上操作一次，系統將自動記錄步驟" : "按下「開始錄製」後親手操作網頁一次")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.secondaryText)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 26)
                        .padding(.horizontal, 12)
                        .background(palette.cardFill)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    } else {
                        VStack(spacing: 6) {
                            ForEach(Array(recorder.recordedActions.enumerated()), id: \.element.id) { index, action in
                                recordedStepRow(index: index + 1, action: action)
                            }
                        }
                    }

                    if let compiled = recorder.lastCompiledWorkflow {
                        dslPreviewCard(compiled)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }

            if let compiled = recorder.lastCompiledWorkflow {
                sectionDivider
                replayFooterBar(compiled)
            }
        }
    }

    private func recordedStepRow(index: Int, action: RecordedBrowserAction) -> some View {
        let boundParam = recorder.parameters.first(where: { $0.boundActionID == action.id })
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("\(index)")
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(palette.secondaryText)
                    .frame(width: 18, height: 18)
                    .background(palette.background)
                    .clipShape(Circle())

                VStack(alignment: .leading, spacing: 2) {
                    Text(action.displaySummary)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(2)

                    if let boundParam {
                        Text("變數：\(boundParam.placeholderToken)")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.accentPurple)
                    }
                }

                Spacer(minLength: 4)

                if action.parameterizableValue != nil {
                    Button {
                        if let existing = boundParam {
                            recorder.removeParameter(id: existing.id)
                            editingParamActionID = nil
                        } else {
                            draftParamName = suggestedParamName(for: action)
                            draftParamDescription = ""
                            editingParamActionID = action.id
                        }
                    } label: {
                        Text(boundParam != nil ? "取消變數" : "設為變數")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(boundParam != nil ? palette.secondaryText : palette.accentPurple)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(palette.background)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    recorder.removeAction(id: action.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(palette.secondaryText)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
            }

            if editingParamActionID == action.id {
                VStack(spacing: 6) {
                    imeInputField("變數名稱（如 sku）", text: $draftParamName, autoFocus: true) {
                        commitParameterBinding(for: action.id)
                    }
                    imeInputField("參數說明（選填）", text: $draftParamDescription) {
                        commitParameterBinding(for: action.id)
                    }
                    HStack(spacing: 6) {
                        Button("取消") {
                            editingParamActionID = nil
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.secondaryText)
                        .padding(.horizontal, 8)
                        .frame(height: 24)

                        Spacer()

                        Button("套用變數") {
                            commitParameterBinding(for: action.id)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(palette.accentPurple)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(8)
        .background(palette.cardFill)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func dslPreviewCard(_ compiled: CompiledDslWorkflow) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("prism-dsl（\(compiled.flattenedStepCount) 步）")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.secondaryText)

                Spacer()

                if !compiled.parameters.isEmpty {
                    Button(showTemplateDsl ? "檢視具象值" : "檢視範本") {
                        showTemplateDsl.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.accentPurple)
                }
            }

            Text(showTemplateDsl ? compiled.templateDsl : compiled.concreteDsl)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(palette.primaryText)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(palette.codeFill)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
    }

    private func replayFooterBar(_ compiled: CompiledDslWorkflow) -> some View {
        HStack(spacing: 8) {
            if recorder.isReplaying {
                Button {
                    recorder.cancelReplay(coreService: coreService)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "stop.circle.fill")
                        Text("停止重播 (Esc)")
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 29)
                    .background(palette.recordRed)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    runOneClickReplay(compiled)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: didJustReplay ? "checkmark" : "play.fill")
                        Text(didJustReplay ? "已重播" : "安全重播")
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.primaryText)
                    .frame(maxWidth: .infinity)
                    .frame(height: 29)
                    .background(palette.cardFill)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(actions.onExecuteLiveAction == nil && coreService == nil)
            }

            Button {
                selectedTab = .publish
            } label: {
                Text("發佈為 MCP 工具")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 29)
                    .background(palette.accentPurple)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    // MARK: - Tab 2: Publish as Zero-Code MCP Tool

    private var publishToolTab: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 10) {
                if let compiled = recorder.lastCompiledWorkflow {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("工具名稱")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.secondaryText)
                        imeInputField("例如：check_inventory", text: $draftToolName, autoFocus: true) {
                            submitPublishTool(compiled)
                        }
                        Text("僅限小寫英文字母開頭加上數字與底線（3–49 字元）。")
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.secondaryText)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("工具說明")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.secondaryText)
                        imeInputField("例如：依商品編號查詢後台即時庫存", text: $draftToolDescription) {
                            submitPublishTool(compiled)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("允許來源（\(compiled.allowOrigins.count)）與步數上限（\(compiled.maxSteps)）")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.secondaryText)
                        Text(compiled.allowOrigins.joined(separator: ", "))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.primaryText)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(palette.cardFill)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }

                    if !compiled.parameters.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("輸入參數（\(compiled.parameters.count)）")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(palette.secondaryText)
                            ForEach(compiled.parameters) { param in
                                HStack {
                                    Text(param.name)
                                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(palette.accentPurple)
                                    Text(param.description.isEmpty ? param.label : param.description)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(palette.secondaryText)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(param.required ? "必填" : "選填")
                                        .font(.system(size: 10))
                                        .foregroundStyle(palette.secondaryText)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(palette.cardFill)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                        }
                    }

                    Button {
                        submitPublishTool(compiled)
                    } label: {
                        HStack(spacing: 6) {
                            if didJustPublish {
                                Image(systemName: "checkmark")
                            }
                            Text(didJustPublish ? "已發佈" : "發佈至本機 MCP 工具")
                        }
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 31)
                        .background(didJustPublish ? palette.successGreen : palette.accentPurple)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 4)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 22, weight: .light))
                            .foregroundStyle(palette.secondaryText)
                        Text("請先於「錄製流程」記錄操作並產生腳本。")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.secondaryText)
                        Button("前往錄製") {
                            selectedTab = .record
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 14)
                        .frame(height: 28)
                        .background(palette.accentPurple)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                }
            }
            .padding(12)
        }
    }

    // MARK: - Tab 3: Manage Published MCP Tools

    private var publishedToolsTab: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(spacing: 8) {
                if registry.tools.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "wrench.and.screwdriver")
                            .font(.system(size: 20, weight: .light))
                            .foregroundStyle(palette.secondaryText)
                        Text("尚未發佈自訂 MCP 工具")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.secondaryText)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                } else {
                    ForEach(registry.tools) { tool in
                        publishedToolCard(tool)
                    }
                }
            }
            .padding(12)
        }
    }

    private func publishedToolCard(_ tool: CustomMcpToolDefinition) -> some View {
        let isExpanded = expandedToolName == tool.name
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(tool.name)
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.primaryText)
                    Text(tool.description)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(2)
                }

                Spacer(minLength: 4)

                Button {
                    if isExpanded {
                        expandedToolName = nil
                    } else {
                        expandedToolName = tool.name
                        toolRunArguments = [:]
                    }
                } label: {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.secondaryText)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)

                Button {
                    do {
                        _ = try registry.removeTool(named: tool.name)
                        if expandedToolName == tool.name {
                            expandedToolName = nil
                        }
                        errorMessage = nil
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.recordRed)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help("刪除工具")
            }

            HStack(spacing: 6) {
                Text("\(tool.maxSteps) 步")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.secondaryText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.background)
                    .clipShape(Capsule())

                if !tool.parameters.isEmpty {
                    Text(tool.parameters.map(\.name).joined(separator: ", "))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.accentPurple)
                        .lineLimit(1)
                }
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(tool.parameters) { param in
                        let binding = Binding<String>(
                            get: { toolRunArguments[param.name] ?? "" },
                            set: { toolRunArguments[param.name] = $0 }
                        )
                        imeInputField("\(param.name)（\(param.description)）", text: binding)
                    }

                    Text(tool.dslTemplate)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.secondaryText)
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.codeFill)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                    if let coreService {
                        Button("執行測試") {
                            NativeIMETextField.commitActiveIMEComposition()
                            runPublishedTool(tool, coreService: coreService)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 27)
                        .background(palette.accentPurple)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(10)
        .background(palette.cardFill)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    // MARK: - Helpers & Actions

    private func imeInputField(
        _ placeholder: String,
        text: Binding<String>,
        autoFocus: Bool = false,
        onSubmit: (@MainActor () -> Void)? = nil
    ) -> some View {
        NativeIMETextField(
            placeholder,
            text: text,
            fontSize: 12.5,
            autoFocus: autoFocus,
            onSubmit: onSubmit
        )
        .padding(.horizontal, 9)
        .frame(height: 30)
        .background(palette.fieldFill)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
    }

    private var sectionDivider: some View {
        Rectangle()
            .fill(palette.divider)
            .frame(height: 1)
    }

    private func toggleRecording() {
        errorMessage = nil
        if recorder.isRecording {
            _ = recorder.stopRecording()
            actions.onStopRecording?()
            compileForPreviewIfNeeded()
        } else {
            let currentURL = actions.onCurrentPageURL?()
            let policy = coreService?.getSecurityPolicy() ?? .safeDefault
            do {
                try recorder.startRecording(initialURL: currentURL, policy: policy)
                actions.onStartRecording?()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func compileForPreviewIfNeeded() {
        guard !recorder.recordedActions.isEmpty else { return }
        let policy = coreService?.getSecurityPolicy() ?? .safeDefault
        do {
            _ = try recorder.compileCurrentSession(policy: policy)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func commitParameterBinding(for actionID: UUID) {
        NativeIMETextField.commitActiveIMEComposition()
        do {
            _ = try recorder.promoteActionToParameter(
                actionID: actionID,
                name: draftParamName,
                label: draftParamName,
                description: draftParamDescription
            )
            editingParamActionID = nil
            errorMessage = nil
            compileForPreviewIfNeeded()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func submitPublishTool(_ compiled: CompiledDslWorkflow) {
        NativeIMETextField.commitActiveIMEComposition()
        let policy = coreService?.getSecurityPolicy() ?? .safeDefault
        do {
            let published = try registry.registerTool(
                name: draftToolName,
                description: draftToolDescription,
                workflow: compiled,
                policy: policy
            )
            errorMessage = nil
            didJustPublish = true
            draftToolName = ""
            draftToolDescription = ""
            actions.onDidPublishTool?(published)
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(900))
                didJustPublish = false
                selectedTab = .tools
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func runOneClickReplay(_ compiled: CompiledDslWorkflow) {
        let liveExecutor = actions.onExecuteLiveAction
        guard liveExecutor != nil || coreService != nil else { return }
        let policy = coreService?.getSecurityPolicy() ?? .safeDefault
        let currentActions = recorder.recordedActions
        errorMessage = nil
        Task { @MainActor in
            do {
                let outcome: WorkflowReplayOutcome
                if let liveExecutor {
                    outcome = try await recorder.replayLive(
                        workflow: compiled,
                        actions: currentActions,
                        liveExecutor: liveExecutor,
                        redActionEvaluator: actions.onRequestRedActionApproval,
                        policy: policy
                    )
                } else if let coreService {
                    outcome = try await recorder.replay(
                        dslSource: compiled.concreteDsl,
                        maxSteps: compiled.maxSteps,
                        coreService: coreService
                    )
                } else {
                    return
                }
                didJustReplay = true
                actions.onDidCompleteReplay?(outcome)
                try? await Task.sleep(for: .milliseconds(1500))
                didJustReplay = false
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func runPublishedTool(_ tool: CustomMcpToolDefinition, coreService: PrismCoreService) {
        errorMessage = nil
        let args = toolRunArguments
        let policy = coreService.getSecurityPolicy()
        Task { @MainActor in
            do {
                let outcome = try await registry.executeTool(
                    named: tool.name,
                    arguments: args,
                    coreService: coreService,
                    policy: policy
                )
                actions.onDidCompleteReplay?(outcome)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func suggestedParamName(for action: RecordedBrowserAction) -> String {
        switch action.kind {
        case .type(_, _, let fieldName, _, _):
            if let fieldName, let valid = WorkflowParameter.sanitizeName(fieldName) {
                return valid
            }
            return "query"
        case .select(_, _, let label):
            if let label, let valid = WorkflowParameter.sanitizeName(label) {
                return valid
            }
            return "option"
        case .navigate:
            return "target_url"
        default:
            return "value"
        }
    }
}

private extension Color {
    init(workflowHex hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}
