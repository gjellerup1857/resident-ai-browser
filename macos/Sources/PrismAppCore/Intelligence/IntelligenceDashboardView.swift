import AppKit
import Combine
import Foundation
import PrismCoreService
import SwiftUI

// ============================================================================
// Project Prism for macOS — Unified Native AI Intelligence Workspace & View
// ============================================================================
// Flagship native SwiftUI dashboard powering the floating AI Toolbox card:
// - Fixed-height non-jittering layout (`460 × 440` pt host) in both Light & Dark modes
// - Brand indigo/periwinkle design tokens (immune to macOS red system accent clashes)
// - Native `Toggle(.switch)` controls, 2x2 Page Remodel grid, and `NativeIMETextField`
//   with full Traditional Chinese Bopomofo IME composition support.

/// Top-level section tabs in `IntelligenceDashboardView`.
public enum IntelligenceDashboardTab: String, CaseIterable, Identifiable, Sendable {
    case qaAndCitations
    case crossTabRadar
    case darkPatternXRay
    case pageRemodel
    case videoTimeline

    public var id: String { rawValue }

    /// Clean, balanced Chinese tab label sized to fit all 5 equal tabs cleanly at 460pt width.
    public var title: String {
        switch self {
        case .qaAndCitations:
            return "問答"
        case .crossTabRadar:
            return "矛盾雷達"
        case .darkPatternXRay:
            return "陷阱偵測"
        case .pageRemodel:
            return "網頁重塑"
        case .videoTimeline:
            return "影片"
        }
    }

    /// Descriptive tooltip shown on hover.
    public var fullTitle: String {
        switch self {
        case .qaAndCitations:
            return "單頁與跨分頁問答引用"
        case .crossTabRadar:
            return "跨分頁矛盾與差異雷達"
        case .darkPatternXRay:
            return "暗黑模式陷阱偵測與頁內標記"
        case .pageRemodel:
            return "就地重塑網頁版面"
        case .videoTimeline:
            return "影片無聲時間軸與數據查核"
        }
    }

    public var symbolName: String {
        switch self {
        case .qaAndCitations:
            return "text.bubble"
        case .crossTabRadar:
            return "arrow.triangle.branch"
        case .darkPatternXRay:
            return "shield.lefthalf.filled"
        case .pageRemodel:
            return "wand.and.stars"
        case .videoTimeline:
            return "play.rectangle"
        }
    }
}

/// Unified coordinator owning all BP-05 native AI engines so integration layers wire
/// `DualTargetCdpBridge`, `CefLiveDebugBridge`, and `OraAIClient` in a single place.
@MainActor
public final class IntelligenceWorkspaceCoordinator: ObservableObject {
    public let researchController: AiReaderResearchController
    public let selectionBar: SelectionActionBarController
    public let remodelEngine: PageRemodelingEngine
    public let radarEngine: CrossTabRadarEngine
    public let videoAssistant: VideoTimelineAssistant

    @Published public var selectedTab: IntelligenceDashboardTab = .qaAndCitations

    /// Optional closure supplying raw HTML of the active tab for Dark Pattern checkbox inspection.
    public var activeTabHTMLProvider: (@MainActor () -> String)?

    public init(
        researchController: AiReaderResearchController,
        selectionBar: SelectionActionBarController,
        remodelEngine: PageRemodelingEngine,
        radarEngine: CrossTabRadarEngine,
        videoAssistant: VideoTimelineAssistant
    ) {
        self.researchController = researchController
        self.selectionBar = selectionBar
        self.remodelEngine = remodelEngine
        self.radarEngine = radarEngine
        self.videoAssistant = videoAssistant
    }

    /// Convenience factory wiring all 5 native intelligence modules to a shared `DualTargetCdpBridge`,
    /// `OraAIClient`, and `OraAIConfigStore`.
    public convenience init(
        bridge: DualTargetCdpBridge,
        researchController: AiReaderResearchController? = nil,
        aiClient: OraAIClient = OraAIClient(),
        configStore: OraAIConfigStore = .shared
    ) {
        let gate = IntelligenceSecurityGate(coreService: bridge.coreService)
        let dispatcher = IntelligenceLLMDispatcher(client: aiClient, configStore: configStore)
        let resolvedResearch = researchController ?? AiReaderResearchController(
            bridge: bridge,
            aiClient: aiClient,
            configStore: configStore
        )
        self.init(
            researchController: resolvedResearch,
            selectionBar: SelectionActionBarController(securityGate: gate, dispatcher: dispatcher),
            remodelEngine: PageRemodelingEngine(securityGate: gate, dispatcher: dispatcher),
            radarEngine: CrossTabRadarEngine(securityGate: gate, dispatcher: dispatcher, bridge: bridge),
            videoAssistant: VideoTimelineAssistant(securityGate: gate, dispatcher: dispatcher)
        )
    }

    /// Returns the active main tab snapshot from `DualTargetCdpBridge`, if any.
    public var activeTabSnapshot: DualTargetHostSnapshot? {
        researchController.bridge.resolveTargetSnapshot(for: DualTargetConstants.activeTabTargetID)
    }

    /// Reads the active tab's Reader text via `DualTargetCdpBridge` (returns `nil` on Zero-AI pages).
    public func readActiveTabContext(maxTokens: UInt32 = 2048) -> (url: String, title: String, content: String)? {
        guard let snap = activeTabSnapshot else { return nil }
        guard let resp = try? researchController.bridge.readPage(
            targetID: DualTargetConstants.activeTabTargetID,
            mode: .reader,
            deltaSinceRev: nil,
            maxTokens: maxTokens
        ) else {
            return nil
        }
        return (snap.url, snap.title, resp.content)
    }

    /// Creates a window-safe `NSHostingView` hosting `IntelligenceDashboardView` without risking
    /// intrinsic-size expansion of the enclosing macOS window or panel.
    public static func makeSafeHostingView(
        coordinator: IntelligenceWorkspaceCoordinator
    ) -> IntelligenceSafeHostingView<IntelligenceDashboardView> {
        IntelligenceSafeHostingView(rootView: IntelligenceDashboardView(coordinator: coordinator))
    }
}

// MARK: - Flagship Brand Design Tokens (Light & Dark, Immune to System Red Accent)

private struct IntelligenceDesignTokens {
    let colorScheme: ColorScheme

    var isDark: Bool { colorScheme == .dark }

    var surface: Color {
        isDark
            ? Color(red: 0x1C / 255.0, green: 0x1E / 255.0, blue: 0x24 / 255.0)
            : Color.white
    }

    var segmentedTrack: Color {
        isDark
            ? Color(red: 0x25 / 255.0, green: 0x28 / 255.0, blue: 0x33 / 255.0)
            : Color(red: 0xF1 / 255.0, green: 0xF3 / 255.0, blue: 0xF8 / 255.0)
    }

    var cardFill: Color {
        isDark
            ? Color(red: 0x24 / 255.0, green: 0x27 / 255.0, blue: 0x31 / 255.0)
            : Color(red: 0xF6 / 255.0, green: 0xF7 / 255.0, blue: 0xFB / 255.0)
    }

    var inputFill: Color {
        isDark
            ? Color(red: 0x14 / 255.0, green: 0x16 / 255.0, blue: 0x1B / 255.0)
            : Color(red: 0xF3 / 255.0, green: 0xF4 / 255.0, blue: 0xF8 / 255.0)
    }

    var border: Color {
        isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.09)
    }

    var subtleBorder: Color {
        isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.06)
    }

    var accent: Color {
        isDark
            ? Color(red: 0x7C / 255.0, green: 0x82 / 255.0, blue: 0xFF / 255.0)
            : Color(red: 0x63 / 255.0, green: 0x66 / 255.0, blue: 0xF1 / 255.0)
    }

    var accentGradient: LinearGradient {
        LinearGradient(
            colors: [
                Color(red: 0x63 / 255.0, green: 0x66 / 255.0, blue: 0xF1 / 255.0),
                Color(red: 0x7C / 255.0, green: 0x5C / 255.0, blue: 0xF6 / 255.0),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    var primaryText: Color {
        isDark
            ? Color.white.opacity(0.93)
            : Color(red: 0x16 / 255.0, green: 0x18 / 255.0, blue: 0x20 / 255.0)
    }

    var secondaryText: Color {
        isDark
            ? Color.white.opacity(0.62)
            : Color(red: 0x5A / 255.0, green: 0x61 / 255.0, blue: 0x70 / 255.0)
    }

    var highRiskTint: Color {
        isDark
            ? Color(red: 0xFB / 255.0, green: 0x71 / 255.0, blue: 0x85 / 255.0)
            : Color(red: 0xDC / 255.0, green: 0x26 / 255.0, blue: 0x26 / 255.0)
    }

    var mediumRiskTint: Color {
        isDark
            ? Color(red: 0xFB / 255.0, green: 0x92 / 255.0, blue: 0x3C / 255.0)
            : Color(red: 0xD9 / 255.0, green: 0x77 / 255.0, blue: 0x06 / 255.0)
    }

    var lowRiskTint: Color {
        isDark
            ? Color(red: 0xFA / 255.0, green: 0xCC / 255.0, blue: 0x15 / 255.0)
            : Color(red: 0xA1 / 255.0, green: 0x62 / 255.0, blue: 0x07 / 255.0)
    }
}

/// Flagship native SwiftUI dashboard unifying Q&A with `[來源 N]` citations, Cross-Tab
/// Contradiction Radar, Dark Pattern Detection, 2x2 Page Remodeling, and Video Timeline.
public struct IntelligenceDashboardView: View {
    @ObservedObject private var coordinator: IntelligenceWorkspaceCoordinator
    @ObservedObject private var researchController: AiReaderResearchController
    @ObservedObject private var remodelEngine: PageRemodelingEngine
    @ObservedObject private var radarEngine: CrossTabRadarEngine
    @ObservedObject private var videoAssistant: VideoTimelineAssistant
    @ObservedObject private var localization = BrowserLocalization.shared
    @Environment(\.colorScheme) private var colorScheme

    @State private var qaInputText: String = ""
    @State private var qaAcrossAllTabs: Bool = false
    @State private var radarUseLLM: Bool = false
    @State private var xrayUseLLM: Bool = false
    @State private var remodelCustomInput: String = ""
    @State private var videoQuestionInput: String = ""
    @State private var videoUseLLM: Bool = true

    private var tokens: IntelligenceDesignTokens {
        IntelligenceDesignTokens(colorScheme: colorScheme)
    }

    @MainActor
    public init(coordinator: IntelligenceWorkspaceCoordinator) {
        self.coordinator = coordinator
        self.researchController = coordinator.researchController
        self.remodelEngine = coordinator.remodelEngine
        self.radarEngine = coordinator.radarEngine
        self.videoAssistant = coordinator.videoAssistant
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            segmentedNavigationBar

            ScrollView(.vertical, showsIndicators: true) {
                activeTabBody
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(.bottom, 6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(tokens.surface)
    }

    // MARK: - Segmented Capsule Navigation Bar (5 Equal Tabs, Zero Truncation at 460pt)

    private var segmentedNavigationBar: some View {
        HStack(spacing: 3) {
            ForEach(IntelligenceDashboardTab.allCases) { tab in
                let isSelected = coordinator.selectedTab == tab
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        coordinator.selectedTab = tab
                    }
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: tab.symbolName)
                            .font(.system(size: 10, weight: .semibold))
                        Text(tab.title)
                            .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.84)
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity)
                    .background(
                        Group {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                    .fill(tokens.accentGradient)
                                    .shadow(
                                        color: tokens.accent.opacity(tokens.isDark ? 0.35 : 0.24),
                                        radius: 4,
                                        y: 1
                                    )
                            } else {
                                Color.clear
                            }
                        }
                    )
                    .foregroundStyle(isSelected ? Color.white : tokens.secondaryText)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(tab.fullTitle)
            }
        }
        .padding(3)
        .frame(maxWidth: .infinity)
        .background(
            tokens.segmentedTrack,
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(tokens.subtleBorder, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var activeTabBody: some View {
        switch coordinator.selectedTab {
        case .qaAndCitations:
            qaSection
        case .crossTabRadar:
            crossTabRadarSection
        case .darkPatternXRay:
            darkPatternXRaySection
        case .pageRemodel:
            pageRemodelSection
        case .videoTimeline:
            videoTimelineSection
        }
    }

    // MARK: - 1. Grounded Q&A & Clickable `[來源 N]` Citations

    private var qaSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                secondaryActionPill(
                    title: localization.t("research.summarize"),
                    symbol: "doc.text",
                    isDisabled: researchController.isLoading
                ) {
                    _ = try? researchController.summarizePage()
                }

                secondaryActionPill(
                    title: localization.t("research.compare_side_panel"),
                    symbol: "rectangle.split.2x1",
                    isDisabled: researchController.isLoading
                ) {
                    _ = try? researchController.compareActiveTabAndSidePanel()
                }
            }

            embeddedSubmitInputRow(
                placeholder: qaAcrossAllTabs ? "針對全部開啟分頁提問…" : "針對目前頁面提問…",
                text: $qaInputText,
                sendSymbol: "arrow.up",
                isDisabled: researchController.isLoading || qaInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                onSubmit: { submitQAQuestion() }
            )

            switchRow(
                title: "跨全部分頁綜合問答",
                subtitle: "自動跳過受保護敏感頁面",
                isOn: $qaAcrossAllTabs
            )

            if let errorMessage = researchController.lastErrorMessage {
                dismissibleErrorBanner(errorMessage) {
                    researchController.clearReport()
                }
            }

            if !researchController.skippedZeroAiURLs.isEmpty {
                Text("已自動跳過 \(researchController.skippedZeroAiURLs.count) 個受保護頁面。")
                    .font(.system(size: 11))
                    .foregroundStyle(tokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let report = researchController.currentReport {
                VStack(alignment: .leading, spacing: 10) {
                    Text(report.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(tokens.primaryText)
                        .fixedSize(horizontal: false, vertical: true)

                    if !report.comparisonRows.isEmpty {
                        comparisonTableSection(report.comparisonRows, citations: report.citations)
                    } else {
                        Text(report.summaryMarkdown)
                            .font(.system(size: 12))
                            .foregroundStyle(tokens.primaryText)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if !report.citations.isEmpty {
                        citationsSection(report.citations)
                    }
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(tokens.cardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(tokens.border, lineWidth: 1)
                )
            } else if researchController.lastErrorMessage == nil {
                guideCard(
                    symbol: "text.bubble",
                    title: "頁面問答與引用定位",
                    detail: "快速整理目前分頁、與側邊欄比對，或針對多個分頁發問並點擊 [來源] 直接高亮原文。"
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func submitQAQuestion() {
        let prompt = qaInputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        let crossTabs = qaAcrossAllTabs
        Task { @MainActor in
            if crossTabs {
                _ = try? await researchController.askAcrossTabs(question: prompt)
            } else {
                _ = try? await researchController.askSinglePage(question: prompt)
            }
        }
    }

    // MARK: - 2. Cross-Tab Contradiction Radar

    private var crossTabRadarSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            primaryActionButton(
                title: radarEngine.isScanningTabs ? "正在比對分頁…" : "掃描開啟分頁矛盾",
                symbol: "arrow.triangle.branch",
                isDisabled: radarEngine.isScanningTabs
            ) {
                Task { @MainActor in
                    _ = try? await radarEngine.analyzeOpenTabs(
                        includeSidePanel: true,
                        useLLMDeepAnalysis: radarUseLLM
                    )
                }
            }

            switchRow(
                title: "加上 AI 深度複核",
                subtitle: "搭配已設定模型補充語意矛盾分析",
                isOn: $radarUseLLM
            )

            if let errorMessage = radarEngine.lastErrorMessage {
                dismissibleErrorBanner(errorMessage) {
                    radarEngine.dismissError()
                }
            }

            if let report = radarEngine.latestRadarReport {
                Text("已比對 \(report.analyzedTabs.count) 個安全分頁，發現 \(report.findings.count) 項差異（跳過 \(report.skippedZeroAiURLs.count) 個受保護頁面）")
                    .font(.system(size: 11))
                    .foregroundStyle(tokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)

                if let note = report.llmDeepAnalysisNote, !note.isEmpty {
                    Text(note)
                        .font(.system(size: 12))
                        .foregroundStyle(tokens.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(tokens.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(tokens.accent.opacity(0.24), lineWidth: 1)
                        )
                }

                if report.findings.isEmpty {
                    guideCard(
                        symbol: "checkmark.circle",
                        title: "未發現明顯衝突",
                        detail: "目前開啟的安全分頁在價格、運費、規格與期限上一致。"
                    )
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(report.findings) { finding in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    severityBadge(finding.severity)
                                    Text(finding.topic)
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(tokens.primaryText)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    Text(finding.category.displayName)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(tokens.secondaryText)
                                        .lineLimit(1)
                                }
                                Text(finding.summary)
                                    .font(.system(size: 12))
                                    .foregroundStyle(tokens.primaryText)
                                    .fixedSize(horizontal: false, vertical: true)

                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 6) {
                                        ForEach(finding.sources) { source in
                                            Button {
                                                radarEngine.focusSource(source)
                                            } label: {
                                                Text(source.badgeLabel)
                                                    .font(.system(size: 10.5, weight: .medium))
                                                    .padding(.horizontal, 8)
                                                    .padding(.vertical, 3)
                                                    .background(tokens.accent.opacity(0.13), in: Capsule())
                                                    .foregroundStyle(tokens.accent)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(tokens.cardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(tokens.border, lineWidth: 1)
                            )
                        }
                    }
                }
            } else {
                guideCard(
                    symbol: "arrow.triangle.branch",
                    title: "跨分頁規格與價格交叉比對",
                    detail: "一次讀取開啟中的多個安全分頁，比對售價、運費、規格數值與活動期限差異，點擊來源即可切回原分頁。"
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 3. Dark Pattern Detection & Page Highlight Toggle

    private var darkPatternXRaySection: some View {
        let activeTarget = DualTargetConstants.activeTabTargetID
        let overlayBinding = Binding<Bool>(
            get: { radarEngine.xrayOverlayEnabledByTarget[activeTarget] == true },
            set: { nextValue in
                Task { @MainActor in
                    _ = try? await radarEngine.toggleXRayOverlay(for: activeTarget, enabled: nextValue)
                }
            }
        )

        return VStack(alignment: .leading, spacing: 10) {
            primaryActionButton(
                title: radarEngine.isScanningXRay ? "正在掃描頁面…" : "掃描此頁暗黑陷阱",
                symbol: "shield.lefthalf.filled",
                isDisabled: radarEngine.isScanningXRay
            ) {
                Task { @MainActor in
                    guard let snap = coordinator.activeTabSnapshot else { return }
                    let ctx = coordinator.readActiveTabContext()
                    let html = coordinator.activeTabHTMLProvider?() ?? ""
                    _ = try? await radarEngine.scanDarkPatterns(
                        url: snap.url,
                        title: snap.title,
                        textContent: ctx?.content ?? "",
                        htmlContent: html,
                        useLLMDeepReview: xrayUseLLM
                    )
                }
            }

            VStack(spacing: 0) {
                switchRow(
                    title: "在頁面上高亮標記",
                    subtitle: radarEngine.latestXRayReport == nil ? "請先執行掃描以啟用頁內透視標記" : "於疑似陷阱區塊加上醒目外框",
                    isOn: overlayBinding,
                    embeddedInCard: true
                )
                .disabled(radarEngine.latestXRayReport == nil)
                .opacity(radarEngine.latestXRayReport == nil ? 0.55 : 1.0)

                Divider()
                    .padding(.horizontal, 10)

                switchRow(
                    title: "加上 AI 條款深度複核",
                    subtitle: "檢查細則中的自動續約與退訂門檻",
                    isOn: $xrayUseLLM,
                    embeddedInCard: true
                )
            }
            .background(tokens.cardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(tokens.border, lineWidth: 1)
            )

            if let errorMessage = radarEngine.lastErrorMessage {
                dismissibleErrorBanner(errorMessage) {
                    radarEngine.dismissError()
                }
            }

            if let report = radarEngine.latestXRayReport {
                if report.findings.isEmpty {
                    guideCard(
                        symbol: "checkmark.shield",
                        title: "未偵測到明顯暗黑模式",
                        detail: "目前在「\(report.title)」未發現假倒數、預勾加購或自動續約陷阱。"
                    )
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(report.findings) { item in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 6) {
                                    severityBadge(item.severity)
                                    Image(systemName: item.category.symbolName)
                                        .font(.system(size: 11))
                                        .foregroundStyle(tokens.secondaryText)
                                    Text(item.title)
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(tokens.primaryText)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Text(item.detail)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(tokens.secondaryText)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text("原文：\(item.evidenceExcerpt)")
                                    .font(.system(size: 11))
                                    .foregroundStyle(tokens.primaryText)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(tokens.inputFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(tokens.cardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(tokens.border, lineWidth: 1)
                            )
                        }
                    }
                }
            } else {
                guideCard(
                    symbol: "shield.lefthalf.filled",
                    title: "結帳與訂閱陷阱檢查",
                    detail: "辨識假倒數計時、預設勾選加購項、難以取消的自動續約條款與結帳隱藏手續費。"
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 4. Generative Page Remodeling (2x2 Mode Card Grid + Custom Instruction Bar)

    private var pageRemodelSection: some View {
        let activeTarget = DualTargetConstants.activeTabTargetID
        let currentPayload = remodelEngine.activePayload(for: activeTarget)
        let columns = [
            GridItem(.flexible(), spacing: 8),
            GridItem(.flexible(), spacing: 8),
        ]

        return VStack(alignment: .leading, spacing: 10) {
            LazyVGrid(columns: columns, spacing: 8) {
                remodelGridCard(
                    title: "純淨閱讀",
                    subtitle: "單欄置中去側欄",
                    symbol: "doc.plaintext",
                    isSelected: currentPayload?.mode == .cleanReader,
                    isDisabled: remodelEngine.isWorking
                ) {
                    applyPresetRemodel(.cleanReader)
                }

                remodelGridCard(
                    title: "規格對比",
                    subtitle: "萃取頁內規格卡片",
                    symbol: "tablecells",
                    isSelected: currentPayload?.mode == .specComparisonCard,
                    isDisabled: remodelEngine.isWorking
                ) {
                    applyPresetRemodel(.specComparisonCard)
                }

                remodelGridCard(
                    title: "隱藏干擾",
                    subtitle: "收起彈窗與橫幅",
                    symbol: "eye.slash",
                    isSelected: currentPayload?.mode == .hideDistractions,
                    isDisabled: remodelEngine.isWorking
                ) {
                    applyPresetRemodel(.hideDistractions)
                }

                remodelGridCard(
                    title: "還原原貌",
                    subtitle: currentPayload == nil ? "目前為原始版面" : "一鍵清除重塑樣式",
                    symbol: "arrow.uturn.backward",
                    isSelected: false,
                    isDisabled: remodelEngine.isWorking || currentPayload == nil
                ) {
                    Task { @MainActor in
                        _ = try? await remodelEngine.restoreOriginal(targetID: activeTarget)
                    }
                }
            }

            embeddedSubmitInputRow(
                placeholder: "自訂樣式指令（例如：放大內文字體並提高對比）",
                text: $remodelCustomInput,
                sendSymbol: "wand.and.stars",
                isDisabled: remodelEngine.isWorking || remodelCustomInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                onSubmit: { applyCustomRemodel() }
            )

            if let errorMessage = remodelEngine.lastErrorMessage {
                dismissibleErrorBanner(errorMessage) {
                    remodelEngine.dismissError()
                }
            }

            if let payload = currentPayload {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(tokens.accent)
                    Text(payload.summary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(tokens.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(tokens.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(tokens.accent.opacity(0.24), lineWidth: 1)
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func remodelGridCard(
        title: String,
        subtitle: String,
        symbol: String,
        isSelected: Bool,
        isDisabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    ZStack {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isSelected ? tokens.accent : tokens.accent.opacity(0.12))
                            .frame(width: 28, height: 28)
                        Image(systemName: symbol)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(isSelected ? Color.white : tokens.accent)
                    }
                    Spacer()
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(tokens.accent)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(tokens.primaryText)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(tokens.secondaryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, minHeight: 78, alignment: .topLeading)
            .background(
                isSelected ? tokens.accent.opacity(tokens.isDark ? 0.16 : 0.08) : tokens.cardFill,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isSelected ? tokens.accent : tokens.border,
                        lineWidth: isSelected ? 1.5 : 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.52 : 1.0)
    }

    private func applyPresetRemodel(_ mode: PageRemodelMode) {
        Task { @MainActor in
            guard let snap = coordinator.activeTabSnapshot else { return }
            _ = try? await remodelEngine.apply(
                mode: mode,
                url: snap.url,
                targetID: DualTargetConstants.activeTabTargetID
            )
        }
    }

    private func applyCustomRemodel() {
        let instruction = remodelCustomInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty else { return }
        Task { @MainActor in
            guard let snap = coordinator.activeTabSnapshot else { return }
            let ctx = coordinator.readActiveTabContext(maxTokens: 1024)
            _ = try? await remodelEngine.apply(
                mode: .customInstruction(instruction),
                url: snap.url,
                targetID: DualTargetConstants.activeTabTargetID,
                pageContextExcerpt: ctx?.content ?? ""
            )
        }
    }

    // MARK: - 5. Video Timeline Assistant

    private var videoTimelineSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let video = videoAssistant.currentVideo {
                HStack(spacing: 9) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(tokens.accent.opacity(0.14))
                            .frame(width: 28, height: 28)
                        Image(systemName: "play.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(tokens.accent)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(video.title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(tokens.primaryText)
                            .lineLimit(1)
                        Text("\(video.captions.count) 段字幕 · \(video.chapters.count) 個章節")
                            .font(.system(size: 10.5))
                            .foregroundStyle(tokens.secondaryText)
                    }
                    Spacer(minLength: 4)
                }
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(tokens.cardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(tokens.border, lineWidth: 1)
                )
            }

            embeddedSubmitInputRow(
                placeholder: "搜尋影片主題（例如：哪裡提到續航或售價？）",
                text: $videoQuestionInput,
                sendSymbol: "arrow.up",
                isDisabled: videoAssistant.isWorking || videoQuestionInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                onSubmit: { submitVideoQuestion() }
            )

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Toggle("", isOn: $videoUseLLM)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .tint(tokens.accent)
                    Text("AI 語意彙整")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(tokens.primaryText)
                }

                Spacer(minLength: 6)

                Button {
                    Task { @MainActor in
                        _ = try? await videoAssistant.verifyMentionedClaims()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.seal")
                            .font(.system(size: 11, weight: .medium))
                        Text("數據查核")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(tokens.cardFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(tokens.border, lineWidth: 1))
                    .foregroundStyle(tokens.primaryText)
                }
                .buttonStyle(.plain)
                .disabled(videoAssistant.isWorking || videoAssistant.currentVideo == nil)
                .opacity((videoAssistant.isWorking || videoAssistant.currentVideo == nil) ? 0.5 : 1.0)
            }

            if let errorMessage = videoAssistant.lastErrorMessage {
                dismissibleErrorBanner(errorMessage) {
                    videoAssistant.dismissError()
                }
            }

            if let answer = videoAssistant.latestAnswer {
                VStack(alignment: .leading, spacing: 8) {
                    Text(answer.answerMarkdown)
                        .font(.system(size: 12))
                        .foregroundStyle(tokens.primaryText)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)

                    if !answer.timestamps.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(answer.timestamps) { ref in
                                HStack(alignment: .top, spacing: 7) {
                                    Button {
                                        videoAssistant.seek(to: ref)
                                    } label: {
                                        Text(ref.label)
                                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(tokens.accent.opacity(0.14), in: Capsule())
                                            .foregroundStyle(tokens.accent)
                                    }
                                    .buttonStyle(.plain)

                                    Text(ref.excerpt)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(tokens.primaryText)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(tokens.cardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(tokens.border, lineWidth: 1)
                )
            } else if let verify = videoAssistant.latestVerificationReport {
                VStack(alignment: .leading, spacing: 7) {
                    Text(verify.summaryMarkdown)
                        .font(.system(size: 12))
                        .foregroundStyle(tokens.primaryText)
                        .fixedSize(horizontal: false, vertical: true)

                    ForEach(verify.items) { item in
                        HStack(alignment: .top, spacing: 7) {
                            Button {
                                videoAssistant.seek(to: item.timestampSeconds)
                            } label: {
                                Text(item.timestampLabel)
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(tokens.accent.opacity(0.14), in: Capsule())
                                    .foregroundStyle(tokens.accent)
                            }
                            .buttonStyle(.plain)

                            VStack(alignment: .leading, spacing: 2) {
                                Text("[\(item.verdict)] \(item.claimText)")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(tokens.primaryText)
                                    .fixedSize(horizontal: false, vertical: true)
                                if !item.explanation.isEmpty {
                                    Text(item.explanation)
                                        .font(.system(size: 11))
                                        .foregroundStyle(tokens.secondaryText)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(tokens.cardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(tokens.border, lineWidth: 1)
                )
            } else {
                guideCard(
                    symbol: "play.rectangle",
                    title: "無聲時間軸定位與查核",
                    detail: "開啟含字幕或章節的影片頁面後，可直接輸入主題定位 [MM:SS] 秒數跳轉，或一鍵查核提及數據。"
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func submitVideoQuestion() {
        let query = videoQuestionInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        let useLLM = videoUseLLM
        Task { @MainActor in
            _ = try? await videoAssistant.ask(question: query, useLLM: useLLM)
        }
    }

    // MARK: - Reusable Modern Components

    private func primaryActionButton(
        title: String,
        symbol: String,
        isDisabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .background(
                tokens.accentGradient,
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .shadow(
                color: tokens.accent.opacity(tokens.isDark ? 0.30 : 0.22),
                radius: 5,
                y: 2
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.55 : 1.0)
    }

    private func secondaryActionPill(
        title: String,
        symbol: String,
        isDisabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(tokens.accent)
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(tokens.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 30)
            .background(tokens.cardFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(tokens.border, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.55 : 1.0)
    }

    private func embeddedSubmitInputRow(
        placeholder: String,
        text: Binding<String>,
        sendSymbol: String,
        isDisabled: Bool,
        onSubmit: @escaping @MainActor () -> Void
    ) -> some View {
        HStack(spacing: 6) {
            NativeIMETextField(
                placeholder,
                text: text,
                fontSize: 12.5,
                onSubmit: onSubmit
            )
            .frame(height: 28)

            Button {
                NativeIMETextField.commitActiveIMEComposition()
                onSubmit()
            } label: {
                Image(systemName: sendSymbol)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(
                        isDisabled
                            ? AnyShapeStyle(tokens.secondaryText.opacity(0.32))
                            : AnyShapeStyle(tokens.accentGradient),
                        in: Circle()
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(isDisabled)
        }
        .padding(.leading, 10)
        .padding(.trailing, 5)
        .padding(.vertical, 4)
        .background(tokens.inputFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(tokens.border, lineWidth: 1)
        )
    }

    private func switchRow(
        title: String,
        subtitle: String? = nil,
        isOn: Binding<Bool>,
        embeddedInCard: Bool = false
    ) -> some View {
        let content = HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(tokens.primaryText)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(tokens.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 6)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .tint(tokens.accent)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)

        return Group {
            if embeddedInCard {
                content
            } else {
                content
                    .background(tokens.cardFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(tokens.subtleBorder, lineWidth: 1)
                    )
            }
        }
    }

    private func guideCard(symbol: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(tokens.accent)
                .frame(width: 24, height: 24)
                .background(tokens.accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tokens.primaryText)
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(tokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tokens.cardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(tokens.subtleBorder, lineWidth: 1)
        )
    }

    private func comparisonTableSection(
        _ rows: [ResearchComparisonRow],
        citations: [ResearchCitation]
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(localization.t("research.col.dimension"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(tokens.secondaryText)
                    .frame(width: 58, alignment: .leading)
                Text(localization.t("research.col.current_tab"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(tokens.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(localization.t("research.col.side_panel"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(tokens.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(tokens.segmentedTrack, in: RoundedRectangle(cornerRadius: 6, style: .continuous))

            ForEach(rows) { row in
                HStack(alignment: .top, spacing: 8) {
                    Text(row.dimension)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(tokens.primaryText)
                        .frame(width: 58, alignment: .leading)

                    comparisonCell(
                        text: row.activeTabValue,
                        citationIndex: row.activeTabCitationIndex,
                        citations: citations
                    )

                    comparisonCell(
                        text: row.sidePanelValue,
                        citationIndex: row.sidePanelCitationIndex,
                        citations: citations
                    )
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(tokens.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(tokens.subtleBorder, lineWidth: 1)
                )
            }
        }
    }

    private func comparisonCell(
        text: String,
        citationIndex: Int,
        citations: [ResearchCitation]
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(tokens.primaryText)
                .fixedSize(horizontal: false, vertical: true)
            if let citation = citations.first(where: { $0.index == citationIndex }) {
                citationPillButton(citation)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func citationsSection(_ citations: [ResearchCitation]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(localization.t("research.sources"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tokens.secondaryText)

            ForEach(citations) { citation in
                HStack(alignment: .top, spacing: 8) {
                    citationPillButton(citation)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(
                                citation.targetKind == .sidePanel
                                    ? localization.t("research.col.side_panel")
                                    : localization.t("research.col.current_tab")
                            )
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(tokens.secondaryText)
                            Text("·")
                                .font(.system(size: 10.5))
                                .foregroundStyle(tokens.secondaryText)
                            Text(citation.title)
                                .font(.system(size: 10.5))
                                .foregroundStyle(tokens.secondaryText)
                                .lineLimit(1)
                        }
                        Text(citation.excerpt)
                            .font(.system(size: 11.5))
                            .foregroundStyle(tokens.primaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    researchController.activeCitation?.index == citation.index
                        ? tokens.accent.opacity(0.12)
                        : tokens.surface,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(
                            researchController.activeCitation?.index == citation.index
                                ? tokens.accent.opacity(0.35)
                                : tokens.subtleBorder,
                            lineWidth: 1
                        )
                )
            }
        }
    }

    private func citationPillButton(_ citation: ResearchCitation) -> some View {
        let isHighlighted = (researchController.activeCitation?.index == citation.index)
        return Button {
            researchController.navigateToCitation(citation)
        } label: {
            Text(citation.markerText)
                .font(.system(size: 10.5, weight: .semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    isHighlighted ? tokens.accent : tokens.accent.opacity(0.14),
                    in: Capsule()
                )
                .foregroundStyle(isHighlighted ? Color.white : tokens.accent)
        }
        .buttonStyle(.plain)
    }

    private func severityBadge(_ severity: RadarRiskSeverity) -> some View {
        let tint: Color
        switch severity {
        case .high: tint = tokens.highRiskTint
        case .medium: tint = tokens.mediumRiskTint
        case .low: tint = tokens.lowRiskTint
        }
        return Text(severity.displayName)
            .font(.system(size: 10.5, weight: .semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
            .overlay(Capsule().strokeBorder(tint.opacity(0.32), lineWidth: 0.75))
            .foregroundStyle(tint)
    }

    private func dismissibleErrorBanner(_ message: String, onDismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(tokens.mediumRiskTint)
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(tokens.primaryText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(tokens.secondaryText)
            }
            .buttonStyle(.plain)
            .help(localization.t("research.dismiss_error"))
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tokens.mediumRiskTint.opacity(0.11), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(tokens.mediumRiskTint.opacity(0.28), lineWidth: 1)
        )
    }
}
