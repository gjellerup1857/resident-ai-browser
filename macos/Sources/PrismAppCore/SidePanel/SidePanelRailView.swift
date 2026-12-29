import AppKit

// ============================================================================
// Project Prism for macOS — Pure Native AppKit 44px Side Panel Rail View
// ============================================================================
// Pure Swift 6 + AppKit (`NSView` + `NSVisualEffectView` `.sidebar` scoped strictly
// to the 44px icon rail). Zero SwiftUI in browser chrome, zero `WKWebView`, zero Electron.
// The opaque CEF webpage container and custom native panel slot sit OUTSIDE any
// `NSVisualEffectView` ancestor with `isOpaque == true` and `allowsVibrancy == false`.

@MainActor
public protocol SidePanelRailViewDelegate: AnyObject {
    func sidePanelRailViewDidClickCollapsedEdge(_ view: SidePanelRailView)
    func sidePanelRailViewDidToggleCollapse(_ view: SidePanelRailView)
    func sidePanelRailViewDidToggleExpand(_ view: SidePanelRailView)
    func sidePanelRailView(_ view: SidePanelRailView, didSelectPinnedApp app: SidePanelPinnedApp)
    func sidePanelRailView(_ view: SidePanelRailView, didSubmitAddressInput input: String)
    func sidePanelRailView(_ view: SidePanelRailView, didToggleAiRead enabled: Bool)
    func sidePanelRailView(_ view: SidePanelRailView, didResizeContentWidth width: CGFloat)
    func sidePanelRailViewDidRequestBack(_ view: SidePanelRailView)
    func sidePanelRailViewDidRequestForward(_ view: SidePanelRailView)
    func sidePanelRailViewDidRequestReload(_ view: SidePanelRailView)
    func sidePanelRailViewDidRequestClose(_ view: SidePanelRailView)
    func sidePanelRailViewDidTriggerEmergencyCancel(_ view: SidePanelRailView)
    func sidePanelRailViewDidClickOraAI(_ view: SidePanelRailView)
    func sidePanelRailViewDidClickMultiAiRelay(_ view: SidePanelRailView)
    func sidePanelRailView(_ view: SidePanelRailView, didClickMcpBridgeButton anchorView: NSView)
    func sidePanelRailViewDidClickAddActiveTab(_ view: SidePanelRailView)
    func sidePanelRailView(_ view: SidePanelRailView, didRequestRemovePinnedApp app: SidePanelPinnedApp)
    func sidePanelRailViewDidDismissErrorBanner(_ view: SidePanelRailView)
}

public extension SidePanelRailViewDelegate {
    func sidePanelRailViewDidClickOraAI(_ view: SidePanelRailView) {}
    func sidePanelRailViewDidClickMultiAiRelay(_ view: SidePanelRailView) {}
    func sidePanelRailView(_ view: SidePanelRailView, didClickMcpBridgeButton anchorView: NSView) {}
    func sidePanelRailViewDidClickAddActiveTab(_ view: SidePanelRailView) {}
    func sidePanelRailView(_ view: SidePanelRailView, didRequestRemovePinnedApp app: SidePanelPinnedApp) {}
    func sidePanelRailViewDidDismissErrorBanner(_ view: SidePanelRailView) {}
}

/// Pure native AppKit view rendering the right-docked 44px Side Panel Rail and full-height
/// opaque content pane (hosting either the isolated CEF `@sidepanel` view or the native Ora AI view).
///
/// Layout invariants:
/// - Hidden / collapsed states occupy strictly `0pt` width with zero residual edge strip or border line.
/// - No top URL/header bar inside the content pane; webpage or Ora AI content starts flush at the top edge.
/// - Bottom of the 44px rail hosts `+` directly above `>` / `<`, and `X` at the very bottom.
@MainActor
public final class SidePanelRailView: NSView {
    public weak var delegate: SidePanelRailViewDelegate?
    public let faviconCache: FaviconCache

    private let backgroundEffect = NSVisualEffectView()
    private let leadingBorder = NSBox()

    // 1. 44px right-docked permanent icon rail
    private let railBarView = NSView()
    private let railLeadingSeparator = NSBox()
    private let oraAIButton = NSButton()
    private let multiAiRelayButton = NSButton()
    private let railTopSeparator = NSBox()
    private let pinnedAppsScrollView = NSScrollView()
    private let pinnedAppsDocumentView = FlippedClipDocumentView()
    private let pinnedAppsStack = NSStackView()
    private let mcpBridgeButton = NSButton()
    private let railAiReadIndicator = NSButton()
    private let railBottomSeparator = NSBox()
    private let addActiveTabButton = NSButton()
    private let expandToggleButton = NSButton()
    private let railCloseButton = NSButton()

    // 2. Resizable opaque content pane (280...640pt), strictly outside NSVisualEffectView
    private let contentPaneView = OpaqueSidePanelSurfaceView(
        darkRed: 0x1B / 255.0,
        darkGreen: 0x1C / 255.0,
        darkBlue: 0x20 / 255.0
    )
    private let resizeHandleView = SidePanelResizeHandleView()
    private let errorBannerView = NSView()
    private let errorBannerLabel = NSTextField(labelWithString: "")
    private let errorDismissButton = NSButton()

    /// Dedicated opaque native container hosting the independent CEF `PrismCefHostView` (`NSView`).
    public let webContentHostSlot: NSView = OpaqueSidePanelSurfaceView(
        darkRed: 0x20 / 255.0,
        darkGreen: 0x21 / 255.0,
        darkBlue: 0x24 / 255.0
    )

    /// Dedicated opaque native container reserved for custom AppKit / SwiftUI sidebar views (e.g. Ora AI).
    public let customPanelHostSlot: NSView = OpaqueSidePanelSurfaceView(
        darkRed: 0x1B / 255.0,
        darkGreen: 0x1C / 255.0,
        darkBlue: 0x20 / 255.0
    )
    private let customPanelPlaceholderLabel = NSTextField(labelWithString: "Ora AI")

    /// Dedicated opaque native container hosting the Multi-AI Tab Relay sidebar panel.
    public let relayPanelHostSlot: NSView = OpaqueSidePanelSurfaceView(
        darkRed: 0x1B / 255.0,
        darkGreen: 0x1C / 255.0,
        darkBlue: 0x20 / 255.0
    )
    private let relayPanelPlaceholderLabel = NSTextField(labelWithString: "多 AI 跨分頁互聊")

    private var totalWidthConstraint: NSLayoutConstraint!
    private var backgroundEffectWidthConstraint: NSLayoutConstraint!
    private var contentPaneWidthConstraint: NSLayoutConstraint!
    private var errorBannerHeightConstraint: NSLayoutConstraint!
    private var positionConstraints: [NSLayoutConstraint] = []
    private var paneInternalHorizontalConstraints: [NSLayoutConstraint] = []
    private var railSeparatorHorizontalConstraints: [NSLayoutConstraint] = []

    /// Current docking side (`.right` default or `.left`).
    public private(set) var sidePosition: SidePanelPosition = .right

    private var pinnedAppButtonsByID: [String: SidePanelPinnedAppButton] = [:]
    private var renderedPinnedApps: [SidePanelPinnedApp] = []
    private var currentState = SidePanelState()
    private var dragStartContentWidth: CGFloat = SidePanelMetrics.defaultContentWidth
    private weak var hostedWebView: NSView?
    private weak var hostedCustomPanelView: NSView?
    private weak var hostedRelayPanelView: NSView?
    private var isMcpBridgeReady: Bool = false
    private var isMcpBridgeActive: Bool = false
    private var isRemoteMcpActive: Bool = false

    private var currentExpandSymbolName: String = "chevron.left"
    private let currentCloseSymbolName: String = "xmark"
    private let currentAddSymbolName: String = "plus"
    private let currentOraAISymbolName: String = "sparkles"
    private let currentMultiAiRelaySymbolName: String = "bubble.left.and.bubble.right"

    // MARK: - Inspectable Read-Only Properties

    public var currentWidthConstant: CGFloat {
        totalWidthConstraint.constant
    }

    /// Always `false`: the legacy 6px edge handle strip has been removed.
    public var isCollapsedEdgeVisible: Bool {
        false
    }

    /// Always `false`: the legacy top URL/header bar has been removed so content starts at the top.
    public var isHeaderBarVisible: Bool {
        false
    }

    public var isRailVisible: Bool {
        !isHidden && !railBarView.isHidden
    }

    public var isContentPaneVisible: Bool {
        !isHidden && !contentPaneView.isHidden
    }

    public var isLeadingBorderVisible: Bool {
        !isHidden && !leadingBorder.isHidden
    }

    public var isCustomPanelVisible: Bool {
        isContentPaneVisible && !customPanelHostSlot.isHidden
    }

    public var isRelayPanelVisible: Bool {
        isContentPaneVisible && !relayPanelHostSlot.isHidden
    }

    public var addressText: String {
        currentState.currentUrl ?? ""
    }

    public var isAiReadToggleOn: Bool {
        currentState.isAiReadEnabled
    }

    public var aiReadButtonTitle: String {
        currentState.isAiReadEnabled ? "AI Read: ON" : "AI Read: OFF"
    }

    public var displayedBlockedCount: Int {
        currentState.blockedRequestCount
    }

    public var displayedErrorMessage: String? {
        errorBannerView.isHidden ? nil : errorBannerLabel.stringValue
    }

    public var mountedWebContentView: NSView? {
        hostedWebView
    }

    public var mountedCustomPanelView: NSView? {
        hostedCustomPanelView
    }

    public var mountedRelayPanelView: NSView? {
        hostedRelayPanelView
    }

    public var renderedPinnedAppCount: Int {
        renderedPinnedApps.count
    }

    public var isTopSeparatorVisible: Bool {
        !isHidden && !railBarView.isHidden && !railTopSeparator.isHidden
    }

    public var expandToggleSymbolName: String {
        currentExpandSymbolName
    }

    public var closeButtonSymbolName: String {
        currentCloseSymbolName
    }

    public var addButtonSymbolName: String {
        currentAddSymbolName
    }

    public var oraAIButtonSymbolName: String {
        currentOraAISymbolName
    }

    public var multiAiRelayButtonSymbolName: String {
        currentMultiAiRelaySymbolName
    }

    public var multiAiRelayButtonFrameInRail: CGRect {
        multiAiRelayButton.frame
    }

    public var mcpBridgeAnchorView: NSView {
        mcpBridgeButton
    }

    public var mcpBridgeButtonFrameInRail: CGRect {
        mcpBridgeButton.frame
    }

    /// Frame of the `+` button in `railBarView` coordinates (for layout verification).
    public var addButtonFrameInRail: CGRect {
        addActiveTabButton.frame
    }

    /// Frame of the `>` / `<` button in `railBarView` coordinates (for layout verification).
    public var expandToggleButtonFrameInRail: CGRect {
        expandToggleButton.frame
    }

    /// Frame of the bottom `X` button in `railBarView` coordinates (for layout verification).
    public var closeButtonFrameInRail: CGRect {
        railCloseButton.frame
    }

    /// Frame of the Ora AI button in `railBarView` coordinates (for layout verification).
    public var oraAIButtonFrameInRail: CGRect {
        oraAIButton.frame
    }

    /// Frame of `webContentHostSlot` in `contentPaneView` coordinates (for full-bleed top verification).
    public var webContentSlotFrameInPane: CGRect {
        webContentHostSlot.frame
    }

    // MARK: - Init

    public init(frame frameRect: NSRect = .zero, faviconCache: FaviconCache = .shared) {
        self.faviconCache = faviconCache
        super.init(frame: frameRect)
        setupHierarchy()
        apply(SidePanelState(), animated: false)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: - View Hierarchy Setup (Pure AppKit + Scoped .sidebar NSVisualEffectView)

    private func setupHierarchy() {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = true
        setContentHuggingPriority(.init(1), for: .vertical)
        setContentCompressionResistancePriority(.init(1), for: .vertical)
        setAccessibilityIdentifier("prism.sidePanel.root")

        totalWidthConstraint = widthAnchor.constraint(equalToConstant: 0)
        totalWidthConstraint.priority = .required
        totalWidthConstraint.isActive = true

        // Scope `backgroundEffect` strictly to the 44px right icon rail so `contentPaneView`
        // (and its embedded CEF WebContents or Ora AI panel) sits outside any
        // `NSVisualEffectView` ancestor with zero behind-window vibrancy bleed.
        backgroundEffect.material = .sidebar
        backgroundEffect.blendingMode = .behindWindow
        backgroundEffect.state = .followsWindowActiveState
        backgroundEffect.wantsLayer = true
        backgroundEffect.layer?.masksToBounds = true
        backgroundEffect.translatesAutoresizingMaskIntoConstraints = false
        addSubview(backgroundEffect)

        setupRailBarView()
        setupContentPaneView()

        leadingBorder.boxType = .separator
        leadingBorder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(leadingBorder)

        backgroundEffectWidthConstraint = backgroundEffect.widthAnchor.constraint(
            equalToConstant: SidePanelMetrics.disabledWidth
        )
        backgroundEffectWidthConstraint.priority = .defaultHigh

        let railWidth = railBarView.widthAnchor.constraint(
            equalToConstant: SidePanelMetrics.railWidth
        )
        railWidth.priority = .defaultHigh

        contentPaneWidthConstraint = contentPaneView.widthAnchor.constraint(
            equalToConstant: SidePanelMetrics.defaultContentWidth
        )
        contentPaneWidthConstraint.priority = .defaultHigh

        NSLayoutConstraint.activate([
            backgroundEffect.topAnchor.constraint(equalTo: topAnchor),
            backgroundEffect.bottomAnchor.constraint(equalTo: bottomAnchor),
            backgroundEffectWidthConstraint,

            leadingBorder.topAnchor.constraint(equalTo: topAnchor),
            leadingBorder.bottomAnchor.constraint(equalTo: bottomAnchor),
            leadingBorder.widthAnchor.constraint(equalToConstant: 1),

            // 44px permanent rail
            railBarView.topAnchor.constraint(equalTo: backgroundEffect.topAnchor),
            railBarView.bottomAnchor.constraint(equalTo: backgroundEffect.bottomAnchor),
            railWidth,

            // Resizable opaque content pane adjacent to the 44px rail
            contentPaneView.topAnchor.constraint(equalTo: topAnchor),
            contentPaneView.bottomAnchor.constraint(equalTo: bottomAnchor),
            contentPaneWidthConstraint,
        ])
        applyPositionConstraints()
    }

    /// Mirrors the 44px rail, opaque content pane, resize handle, and expand chevron for `.right` vs `.left` docking.
    public func setPosition(_ position: SidePanelPosition) {
        guard sidePosition != position else { return }
        sidePosition = position
        applyPositionConstraints()
        let isExpanded = currentState.isVisuallyVisible
            && currentState.effectiveTotalWidth > 0
            && currentState.effectiveRenderedMode == .expanded
        updateExpandToggleAppearance(isExpanded: isExpanded)
        needsLayout = true
    }

    private func applyPositionConstraints() {
        NSLayoutConstraint.deactivate(positionConstraints)
        NSLayoutConstraint.deactivate(paneInternalHorizontalConstraints)
        NSLayoutConstraint.deactivate(railSeparatorHorizontalConstraints)

        switch sidePosition {
        case .right:
            positionConstraints = [
                backgroundEffect.trailingAnchor.constraint(equalTo: trailingAnchor),
                railBarView.trailingAnchor.constraint(equalTo: backgroundEffect.trailingAnchor),
                contentPaneView.trailingAnchor.constraint(equalTo: backgroundEffect.leadingAnchor),
                leadingBorder.leadingAnchor.constraint(equalTo: leadingAnchor),
            ]
            railSeparatorHorizontalConstraints = [
                railLeadingSeparator.leadingAnchor.constraint(equalTo: railBarView.leadingAnchor),
            ]
            paneInternalHorizontalConstraints = [
                resizeHandleView.leadingAnchor.constraint(equalTo: contentPaneView.leadingAnchor),
                errorBannerView.leadingAnchor.constraint(equalTo: resizeHandleView.trailingAnchor),
                errorBannerView.trailingAnchor.constraint(equalTo: contentPaneView.trailingAnchor),
                webContentHostSlot.leadingAnchor.constraint(equalTo: resizeHandleView.trailingAnchor),
                webContentHostSlot.trailingAnchor.constraint(equalTo: contentPaneView.trailingAnchor),
                customPanelHostSlot.leadingAnchor.constraint(equalTo: resizeHandleView.trailingAnchor),
                customPanelHostSlot.trailingAnchor.constraint(equalTo: contentPaneView.trailingAnchor),
                relayPanelHostSlot.leadingAnchor.constraint(equalTo: resizeHandleView.trailingAnchor),
                relayPanelHostSlot.trailingAnchor.constraint(equalTo: contentPaneView.trailingAnchor),
            ]
        case .left:
            positionConstraints = [
                backgroundEffect.leadingAnchor.constraint(equalTo: leadingAnchor),
                railBarView.leadingAnchor.constraint(equalTo: backgroundEffect.leadingAnchor),
                contentPaneView.leadingAnchor.constraint(equalTo: backgroundEffect.trailingAnchor),
                leadingBorder.trailingAnchor.constraint(equalTo: trailingAnchor),
            ]
            railSeparatorHorizontalConstraints = [
                railLeadingSeparator.trailingAnchor.constraint(equalTo: railBarView.trailingAnchor),
            ]
            paneInternalHorizontalConstraints = [
                resizeHandleView.trailingAnchor.constraint(equalTo: contentPaneView.trailingAnchor),
                errorBannerView.leadingAnchor.constraint(equalTo: contentPaneView.leadingAnchor),
                errorBannerView.trailingAnchor.constraint(equalTo: resizeHandleView.leadingAnchor),
                webContentHostSlot.leadingAnchor.constraint(equalTo: contentPaneView.leadingAnchor),
                webContentHostSlot.trailingAnchor.constraint(equalTo: resizeHandleView.leadingAnchor),
                customPanelHostSlot.leadingAnchor.constraint(equalTo: contentPaneView.leadingAnchor),
                customPanelHostSlot.trailingAnchor.constraint(equalTo: resizeHandleView.leadingAnchor),
                relayPanelHostSlot.leadingAnchor.constraint(equalTo: contentPaneView.leadingAnchor),
                relayPanelHostSlot.trailingAnchor.constraint(equalTo: resizeHandleView.leadingAnchor),
            ]
        }

        NSLayoutConstraint.activate(positionConstraints)
        NSLayoutConstraint.activate(railSeparatorHorizontalConstraints)
        NSLayoutConstraint.activate(paneInternalHorizontalConstraints)
    }

    private func setupRailBarView() {
        railBarView.translatesAutoresizingMaskIntoConstraints = false
        railBarView.wantsLayer = true
        railBarView.layer?.masksToBounds = true
        railBarView.setContentHuggingPriority(.init(1), for: .vertical)
        railBarView.setContentCompressionResistancePriority(.init(1), for: .vertical)
        railBarView.setAccessibilityIdentifier("prism.sidePanel.rail44")
        backgroundEffect.addSubview(railBarView)

        railLeadingSeparator.boxType = .separator
        railLeadingSeparator.translatesAutoresizingMaskIntoConstraints = false
        railBarView.addSubview(railLeadingSeparator)

        // Top: Ora AI dedicated entry button + independent Multi-AI Relay entry button directly beneath
        configureRailIconButton(
            oraAIButton,
            symbol: currentOraAISymbolName,
            pointSize: 15,
            tooltip: "Ora AI",
            accessibilityID: "prism.sidePanel.oraAIButton",
            action: #selector(handleOraAIClicked)
        )

        configureRailIconButton(
            multiAiRelayButton,
            symbol: currentMultiAiRelaySymbolName,
            pointSize: 14,
            tooltip: "多 AI 跨分頁互聊（Relay）",
            accessibilityID: "prism.sidePanel.multiAiRelayButton",
            action: #selector(handleMultiAiRelayClicked)
        )

        railTopSeparator.boxType = .separator
        railTopSeparator.translatesAutoresizingMaskIntoConstraints = false

        // Middle: scrollable pinned apps list
        pinnedAppsScrollView.drawsBackground = false
        pinnedAppsScrollView.borderType = .noBorder
        pinnedAppsScrollView.hasVerticalScroller = false
        pinnedAppsScrollView.hasHorizontalScroller = false
        pinnedAppsScrollView.autohidesScrollers = true
        pinnedAppsScrollView.translatesAutoresizingMaskIntoConstraints = false
        pinnedAppsScrollView.setContentHuggingPriority(.init(1), for: .vertical)
        pinnedAppsScrollView.setContentCompressionResistancePriority(.init(1), for: .vertical)
        pinnedAppsScrollView.setAccessibilityIdentifier("prism.sidePanel.pinnedAppsScroll")

        pinnedAppsDocumentView.translatesAutoresizingMaskIntoConstraints = false
        pinnedAppsStack.orientation = .vertical
        pinnedAppsStack.alignment = .centerX
        pinnedAppsStack.distribution = .gravityAreas
        pinnedAppsStack.spacing = 6
        pinnedAppsStack.translatesAutoresizingMaskIntoConstraints = false

        pinnedAppsDocumentView.addSubview(pinnedAppsStack)
        pinnedAppsScrollView.documentView = pinnedAppsDocumentView

        // Bottom controls (top-to-bottom):
        //   [MCP Browser Bridge for SidePanel Web LLMs]
        //   [AI Read eye toggle]
        //   --- separator ---
        //   [+]  (directly above > / <)
        //   [> / <]
        //   [X]  (very bottom)
        configureRailIconButton(
            mcpBridgeButton,
            symbol: "bolt.horizontal.circle",
            pointSize: 13.5,
            tooltip: "側邊欄網頁 AI ⇄ MCP 瀏覽器操控橋接",
            accessibilityID: "prism.sidePanel.mcpBridgeButton",
            action: #selector(handleMcpBridgeClicked)
        )

        configureRailIconButton(
            railAiReadIndicator,
            symbol: "eye",
            pointSize: 13,
            tooltip: "允許 AI 讀取側邊欄",
            accessibilityID: "prism.sidePanel.railAiReadButton",
            action: #selector(handleAiReadToggleClicked)
        )

        railBottomSeparator.boxType = .separator
        railBottomSeparator.translatesAutoresizingMaskIntoConstraints = false

        configureRailIconButton(
            addActiveTabButton,
            symbol: currentAddSymbolName,
            pointSize: 14,
            tooltip: "將目前分頁加入側邊欄",
            accessibilityID: "prism.sidePanel.addActiveTabButton",
            action: #selector(handleAddActiveTabClicked)
        )

        configureRailIconButton(
            expandToggleButton,
            symbol: currentExpandSymbolName,
            pointSize: 13,
            tooltip: "展開側邊欄",
            accessibilityID: "prism.sidePanel.expandToggle",
            action: #selector(handleExpandToggleClicked)
        )

        configureRailIconButton(
            railCloseButton,
            symbol: currentCloseSymbolName,
            pointSize: 13,
            tooltip: "關閉側邊欄",
            accessibilityID: "prism.sidePanel.railCloseButton",
            action: #selector(handleCloseClicked)
        )

        railBarView.addSubview(oraAIButton)
        railBarView.addSubview(multiAiRelayButton)
        railBarView.addSubview(railTopSeparator)
        railBarView.addSubview(pinnedAppsScrollView)
        railBarView.addSubview(mcpBridgeButton)
        railBarView.addSubview(railAiReadIndicator)
        railBarView.addSubview(railBottomSeparator)
        railBarView.addSubview(addActiveTabButton)
        railBarView.addSubview(expandToggleButton)
        railBarView.addSubview(railCloseButton)

        NSLayoutConstraint.activate([
            railLeadingSeparator.topAnchor.constraint(equalTo: railBarView.topAnchor),
            railLeadingSeparator.bottomAnchor.constraint(equalTo: railBarView.bottomAnchor),
            railLeadingSeparator.widthAnchor.constraint(equalToConstant: 1),

            // Top: Ora AI -> Multi-AI Relay
            oraAIButton.centerXAnchor.constraint(equalTo: railBarView.centerXAnchor),
            oraAIButton.topAnchor.constraint(equalTo: railBarView.topAnchor, constant: 10),
            oraAIButton.widthAnchor.constraint(equalToConstant: 32),
            oraAIButton.heightAnchor.constraint(equalToConstant: 32),

            multiAiRelayButton.centerXAnchor.constraint(equalTo: railBarView.centerXAnchor),
            multiAiRelayButton.topAnchor.constraint(equalTo: oraAIButton.bottomAnchor, constant: 10),
            multiAiRelayButton.widthAnchor.constraint(equalToConstant: 32),
            multiAiRelayButton.heightAnchor.constraint(equalToConstant: 32),

            railTopSeparator.centerXAnchor.constraint(equalTo: railBarView.centerXAnchor),
            railTopSeparator.topAnchor.constraint(equalTo: multiAiRelayButton.bottomAnchor, constant: 8),
            railTopSeparator.widthAnchor.constraint(equalToConstant: 20),
            railTopSeparator.heightAnchor.constraint(equalToConstant: 1),

            // Middle: pinned websites
            pinnedAppsScrollView.leadingAnchor.constraint(equalTo: railBarView.leadingAnchor, constant: 4),
            pinnedAppsScrollView.trailingAnchor.constraint(equalTo: railBarView.trailingAnchor, constant: -4),
            pinnedAppsScrollView.topAnchor.constraint(equalTo: railTopSeparator.bottomAnchor, constant: 8),
            pinnedAppsScrollView.bottomAnchor.constraint(equalTo: mcpBridgeButton.topAnchor, constant: -8),

            pinnedAppsDocumentView.leadingAnchor.constraint(equalTo: pinnedAppsScrollView.contentView.leadingAnchor),
            pinnedAppsDocumentView.topAnchor.constraint(equalTo: pinnedAppsScrollView.contentView.topAnchor),
            pinnedAppsDocumentView.widthAnchor.constraint(equalTo: pinnedAppsScrollView.contentView.widthAnchor),

            pinnedAppsStack.leadingAnchor.constraint(equalTo: pinnedAppsDocumentView.leadingAnchor),
            pinnedAppsStack.trailingAnchor.constraint(equalTo: pinnedAppsDocumentView.trailingAnchor),
            pinnedAppsStack.topAnchor.constraint(equalTo: pinnedAppsDocumentView.topAnchor),
            pinnedAppsStack.bottomAnchor.constraint(equalTo: pinnedAppsDocumentView.bottomAnchor),

            // Bottom stack anchored cleanly from the bottom edge upward:
            // X (bottom) <- >/< <- + <- separator <- AI Read <- MCP Bridge
            railCloseButton.centerXAnchor.constraint(equalTo: railBarView.centerXAnchor),
            railCloseButton.bottomAnchor.constraint(equalTo: railBarView.bottomAnchor, constant: -10),
            railCloseButton.widthAnchor.constraint(equalToConstant: 30),
            railCloseButton.heightAnchor.constraint(equalToConstant: 28),

            expandToggleButton.centerXAnchor.constraint(equalTo: railBarView.centerXAnchor),
            expandToggleButton.bottomAnchor.constraint(equalTo: railCloseButton.topAnchor, constant: -6),
            expandToggleButton.widthAnchor.constraint(equalToConstant: 30),
            expandToggleButton.heightAnchor.constraint(equalToConstant: 28),

            addActiveTabButton.centerXAnchor.constraint(equalTo: railBarView.centerXAnchor),
            addActiveTabButton.bottomAnchor.constraint(equalTo: expandToggleButton.topAnchor, constant: -6),
            addActiveTabButton.widthAnchor.constraint(equalToConstant: 30),
            addActiveTabButton.heightAnchor.constraint(equalToConstant: 28),

            railBottomSeparator.centerXAnchor.constraint(equalTo: railBarView.centerXAnchor),
            railBottomSeparator.bottomAnchor.constraint(equalTo: addActiveTabButton.topAnchor, constant: -8),
            railBottomSeparator.widthAnchor.constraint(equalToConstant: 20),
            railBottomSeparator.heightAnchor.constraint(equalToConstant: 1),

            railAiReadIndicator.centerXAnchor.constraint(equalTo: railBarView.centerXAnchor),
            railAiReadIndicator.bottomAnchor.constraint(equalTo: railBottomSeparator.topAnchor, constant: -8),
            railAiReadIndicator.widthAnchor.constraint(equalToConstant: 30),
            railAiReadIndicator.heightAnchor.constraint(equalToConstant: 28),

            mcpBridgeButton.centerXAnchor.constraint(equalTo: railBarView.centerXAnchor),
            mcpBridgeButton.bottomAnchor.constraint(equalTo: railAiReadIndicator.topAnchor, constant: -8),
            mcpBridgeButton.widthAnchor.constraint(equalToConstant: 30),
            mcpBridgeButton.heightAnchor.constraint(equalToConstant: 28),
        ])
    }

    private func setupContentPaneView() {
        contentPaneView.translatesAutoresizingMaskIntoConstraints = false
        contentPaneView.wantsLayer = true
        contentPaneView.layer?.masksToBounds = true
        contentPaneView.setContentHuggingPriority(.init(1), for: .vertical)
        contentPaneView.setContentHuggingPriority(.init(1), for: .horizontal)
        contentPaneView.setContentCompressionResistancePriority(.init(1), for: .vertical)
        contentPaneView.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        contentPaneView.setAccessibilityIdentifier("prism.sidePanel.contentPane")
        addSubview(contentPaneView)

        resizeHandleView.translatesAutoresizingMaskIntoConstraints = false
        resizeHandleView.toolTip = "拖曳調整側邊欄寬度"
        resizeHandleView.onDragBegan = { [weak self] in
            guard let self else { return }
            self.dragStartContentWidth = self.currentState.contentWidth
        }
        resizeHandleView.onDragDeltaX = { [weak self] deltaX in
            guard let self else { return }
            // Right-docked pane widens when dragging left (-deltaX); left-docked widens when dragging right (+deltaX).
            let signedDelta = (self.sidePosition == .right) ? -deltaX : deltaX
            let proposed = SidePanelMetrics.clampedContentWidth(self.dragStartContentWidth + signedDelta)
            self.delegate?.sidePanelRailView(self, didResizeContentWidth: proposed)
        }

        // Security error banner (hidden, 0pt height unless Zero-AI / Taint blocks a navigation).
        errorBannerView.wantsLayer = true
        errorBannerView.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.14).cgColor
        errorBannerView.isHidden = true
        errorBannerView.translatesAutoresizingMaskIntoConstraints = false
        errorBannerView.setAccessibilityIdentifier("prism.sidePanel.errorBanner")

        errorBannerLabel.font = .systemFont(ofSize: 11, weight: .medium)
        errorBannerLabel.textColor = .systemRed
        errorBannerLabel.lineBreakMode = .byTruncatingTail
        errorBannerLabel.translatesAutoresizingMaskIntoConstraints = false

        errorDismissButton.isBordered = false
        errorDismissButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "關閉提示")
        errorDismissButton.symbolConfiguration = .init(pointSize: 10, weight: .regular)
        errorDismissButton.contentTintColor = .systemRed
        errorDismissButton.target = self
        errorDismissButton.action = #selector(handleDismissErrorBannerClicked)
        errorDismissButton.translatesAutoresizingMaskIntoConstraints = false
        errorDismissButton.setAccessibilityIdentifier("prism.sidePanel.errorDismissButton")

        errorBannerView.addSubview(errorBannerLabel)
        errorBannerView.addSubview(errorDismissButton)

        webContentHostSlot.translatesAutoresizingMaskIntoConstraints = false
        webContentHostSlot.wantsLayer = true
        webContentHostSlot.layer?.masksToBounds = true
        webContentHostSlot.setContentHuggingPriority(.init(1), for: .vertical)
        webContentHostSlot.setContentHuggingPriority(.init(1), for: .horizontal)
        webContentHostSlot.setContentCompressionResistancePriority(.init(1), for: .vertical)
        webContentHostSlot.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        webContentHostSlot.setAccessibilityIdentifier("prism.sidePanel.webContentHostSlot")

        customPanelHostSlot.translatesAutoresizingMaskIntoConstraints = false
        customPanelHostSlot.wantsLayer = true
        customPanelHostSlot.layer?.masksToBounds = true
        customPanelHostSlot.setContentHuggingPriority(.init(1), for: .vertical)
        customPanelHostSlot.setContentHuggingPriority(.init(1), for: .horizontal)
        customPanelHostSlot.setContentCompressionResistancePriority(.init(1), for: .vertical)
        customPanelHostSlot.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        customPanelHostSlot.isHidden = true
        customPanelHostSlot.setAccessibilityIdentifier("prism.sidePanel.customPanelHostSlot")

        customPanelPlaceholderLabel.font = .systemFont(ofSize: 13, weight: .medium)
        customPanelPlaceholderLabel.textColor = .secondaryLabelColor
        customPanelPlaceholderLabel.alignment = .center
        customPanelPlaceholderLabel.translatesAutoresizingMaskIntoConstraints = false
        customPanelHostSlot.addSubview(customPanelPlaceholderLabel)

        relayPanelHostSlot.translatesAutoresizingMaskIntoConstraints = false
        relayPanelHostSlot.wantsLayer = true
        relayPanelHostSlot.layer?.masksToBounds = true
        relayPanelHostSlot.setContentHuggingPriority(.init(1), for: .vertical)
        relayPanelHostSlot.setContentHuggingPriority(.init(1), for: .horizontal)
        relayPanelHostSlot.setContentCompressionResistancePriority(.init(1), for: .vertical)
        relayPanelHostSlot.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        relayPanelHostSlot.isHidden = true
        relayPanelHostSlot.setAccessibilityIdentifier("prism.sidePanel.relayPanelHostSlot")

        relayPanelPlaceholderLabel.font = .systemFont(ofSize: 13, weight: .medium)
        relayPanelPlaceholderLabel.textColor = .secondaryLabelColor
        relayPanelPlaceholderLabel.alignment = .center
        relayPanelPlaceholderLabel.translatesAutoresizingMaskIntoConstraints = false
        relayPanelHostSlot.addSubview(relayPanelPlaceholderLabel)

        contentPaneView.addSubview(resizeHandleView)
        contentPaneView.addSubview(errorBannerView)
        contentPaneView.addSubview(webContentHostSlot)
        contentPaneView.addSubview(customPanelHostSlot)
        contentPaneView.addSubview(relayPanelHostSlot)

        errorBannerHeightConstraint = errorBannerView.heightAnchor.constraint(equalToConstant: 0)

        NSLayoutConstraint.activate([
            resizeHandleView.topAnchor.constraint(equalTo: contentPaneView.topAnchor),
            resizeHandleView.bottomAnchor.constraint(equalTo: contentPaneView.bottomAnchor),
            resizeHandleView.widthAnchor.constraint(equalToConstant: 5),

            // No top header bar: error banner (0pt when idle) & content slots start flush at contentPaneView.topAnchor.
            errorBannerView.topAnchor.constraint(equalTo: contentPaneView.topAnchor),
            errorBannerHeightConstraint,

            errorBannerLabel.leadingAnchor.constraint(equalTo: errorBannerView.leadingAnchor, constant: 8),
            errorBannerLabel.trailingAnchor.constraint(equalTo: errorDismissButton.leadingAnchor, constant: -6),
            errorBannerLabel.centerYAnchor.constraint(equalTo: errorBannerView.centerYAnchor),

            errorDismissButton.trailingAnchor.constraint(equalTo: errorBannerView.trailingAnchor, constant: -6),
            errorDismissButton.centerYAnchor.constraint(equalTo: errorBannerView.centerYAnchor),
            errorDismissButton.widthAnchor.constraint(equalToConstant: 18),
            errorDismissButton.heightAnchor.constraint(equalToConstant: 18),

            webContentHostSlot.topAnchor.constraint(equalTo: errorBannerView.bottomAnchor),
            webContentHostSlot.bottomAnchor.constraint(equalTo: contentPaneView.bottomAnchor),

            customPanelHostSlot.topAnchor.constraint(equalTo: errorBannerView.bottomAnchor),
            customPanelHostSlot.bottomAnchor.constraint(equalTo: contentPaneView.bottomAnchor),

            customPanelPlaceholderLabel.centerXAnchor.constraint(equalTo: customPanelHostSlot.centerXAnchor),
            customPanelPlaceholderLabel.centerYAnchor.constraint(equalTo: customPanelHostSlot.centerYAnchor),

            relayPanelHostSlot.topAnchor.constraint(equalTo: errorBannerView.bottomAnchor),
            relayPanelHostSlot.bottomAnchor.constraint(equalTo: contentPaneView.bottomAnchor),

            relayPanelPlaceholderLabel.centerXAnchor.constraint(equalTo: relayPanelHostSlot.centerXAnchor),
            relayPanelPlaceholderLabel.centerYAnchor.constraint(equalTo: relayPanelHostSlot.centerYAnchor),
        ])
    }

    private func configureRailIconButton(
        _ button: NSButton,
        symbol: String,
        pointSize: CGFloat = 13,
        tooltip: String,
        accessibilityID: String,
        action: Selector
    ) {
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 7
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.symbolConfiguration = .init(pointSize: pointSize, weight: .regular)
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = tooltip
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setAccessibilityIdentifier(accessibilityID)
    }

    // MARK: - State Application & Content Slot Mounting

    public func apply(_ state: SidePanelState, animated: Bool) {
        currentState = state

        let renderedMode = state.effectiveRenderedMode
        let targetWidth = state.effectiveTotalWidth
        let hasVisibleChrome = state.isVisuallyVisible && targetWidth > 0
        let clampedContentWidth = SidePanelMetrics.clampedContentWidth(state.contentWidth)
        let targetEffectWidth: CGFloat = hasVisibleChrome
            ? SidePanelMetrics.railWidth
            : SidePanelMetrics.disabledWidth

        let isExpanded = hasVisibleChrome && renderedMode == .expanded
        let showingOraAI = isExpanded && state.activeContentKind == .oraAI
        let showingRelay = isExpanded && state.activeContentKind == .multiAiRelay
        let showingWeb = isExpanded && state.activeContentKind == .web

        let applyLayout: @MainActor () -> Void = {
            self.totalWidthConstraint.constant = targetWidth
            self.backgroundEffectWidthConstraint.constant = targetEffectWidth
            self.contentPaneWidthConstraint.constant = isExpanded ? clampedContentWidth : 0
            self.isHidden = !hasVisibleChrome
            self.railBarView.isHidden = !hasVisibleChrome
            self.contentPaneView.isHidden = !isExpanded
            self.leadingBorder.isHidden = !hasVisibleChrome
            self.railLeadingSeparator.isHidden = !isExpanded
            self.webContentHostSlot.isHidden = !showingWeb
            self.customPanelHostSlot.isHidden = !showingOraAI
            self.relayPanelHostSlot.isHidden = !showingRelay
        }

        // Skip implicit superview layout animation while hosted inside a floating child window
        // (`SidePanelOverlayWindow`), whose frame is resized synchronously by `WebContentContainerView`.
        let isHostedInChildOverlayWindow = (window?.parent != nil)
        let shouldAnimate = animated
            && !isHostedInChildOverlayWindow
            && (window?.isVisible == true)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if shouldAnimate {
            PrismMotion.animate(duration: PrismMotion.fastDuration) {
                applyLayout()
                self.superview?.layoutSubtreeIfNeeded()
            }
        } else {
            applyLayout()
            self.needsLayout = true
            self.needsDisplay = true
        }

        updateExpandToggleAppearance(isExpanded: isExpanded)
        updateOraAIAppearance(isSelected: showingOraAI)
        updateMultiAiRelayAppearance(isSelected: showingRelay)
        updateMcpBridgeAppearance()
        updateAiReadAppearance(enabled: state.isAiReadEnabled)
        updateErrorBanner(message: state.lastNavigationErrorMessage)
        syncPinnedAppButtons(
            apps: state.pinnedApps,
            activeAppID: showingWeb ? state.activePinnedAppID : nil
        )
    }

    /// Mounts or clears the independent CEF `NSView` inside the opaque web content slot.
    public func mountWebContentView(_ view: NSView?) {
        if let existing = hostedWebView, existing !== view {
            existing.removeFromSuperview()
            hostedWebView = nil
        }

        // Remove any orphaned views to guarantee zero retained host views after teardown.
        for subview in webContentHostSlot.subviews where subview !== view {
            subview.removeFromSuperview()
        }

        guard let view else {
            hostedWebView = nil
            return
        }

        view.translatesAutoresizingMaskIntoConstraints = false
        if view.superview !== webContentHostSlot {
            webContentHostSlot.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: webContentHostSlot.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: webContentHostSlot.trailingAnchor),
                view.topAnchor.constraint(equalTo: webContentHostSlot.topAnchor),
                view.bottomAnchor.constraint(equalTo: webContentHostSlot.bottomAnchor),
            ])
        }
        hostedWebView = view
    }

    /// Mounts or clears a custom native AppKit / SwiftUI `NSView` (e.g. `OraAISidebarView`)
    /// inside `customPanelHostSlot` without disturbing the mounted CEF webpage view.
    public func setCustomPanelView(_ view: NSView?) {
        if let existing = hostedCustomPanelView, existing !== view {
            existing.removeFromSuperview()
            hostedCustomPanelView = nil
        }

        for subview in customPanelHostSlot.subviews where subview !== view && subview !== customPanelPlaceholderLabel {
            subview.removeFromSuperview()
        }

        guard let view else {
            hostedCustomPanelView = nil
            customPanelPlaceholderLabel.isHidden = false
            return
        }

        customPanelPlaceholderLabel.isHidden = true
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentHuggingPriority(.init(1), for: .vertical)
        view.setContentHuggingPriority(.init(1), for: .horizontal)
        view.setContentCompressionResistancePriority(.init(1), for: .vertical)
        view.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        if view.superview !== customPanelHostSlot {
            customPanelHostSlot.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: customPanelHostSlot.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: customPanelHostSlot.trailingAnchor),
                view.topAnchor.constraint(equalTo: customPanelHostSlot.topAnchor),
                view.bottomAnchor.constraint(equalTo: customPanelHostSlot.bottomAnchor),
            ])
        }
        hostedCustomPanelView = view
    }

    /// Mounts or clears the native Multi-AI Tab Relay view inside `relayPanelHostSlot`.
    public func setRelayPanelView(_ view: NSView?) {
        if let existing = hostedRelayPanelView, existing !== view {
            existing.removeFromSuperview()
            hostedRelayPanelView = nil
        }

        for subview in relayPanelHostSlot.subviews where subview !== view && subview !== relayPanelPlaceholderLabel {
            subview.removeFromSuperview()
        }

        guard let view else {
            hostedRelayPanelView = nil
            relayPanelPlaceholderLabel.isHidden = false
            return
        }

        relayPanelPlaceholderLabel.isHidden = true
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentHuggingPriority(.init(1), for: .vertical)
        view.setContentHuggingPriority(.init(1), for: .horizontal)
        view.setContentCompressionResistancePriority(.init(1), for: .vertical)
        view.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        if view.superview !== relayPanelHostSlot {
            relayPanelHostSlot.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: relayPanelHostSlot.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: relayPanelHostSlot.trailingAnchor),
                view.topAnchor.constraint(equalTo: relayPanelHostSlot.topAnchor),
                view.bottomAnchor.constraint(equalTo: relayPanelHostSlot.bottomAnchor),
            ])
        }
        hostedRelayPanelView = view
    }

    /// Updates visual indicator on the 44px rail MCP Bridge button reflecting local/remote MCP readiness and active bridging.
    public func updateMcpBridgeStatus(
        isMcpReady: Bool,
        isBridgeActive: Bool,
        isRemoteActive: Bool
    ) {
        self.isMcpBridgeReady = isMcpReady
        self.isMcpBridgeActive = isBridgeActive
        self.isRemoteMcpActive = isRemoteActive
        updateMcpBridgeAppearance()
    }

    /// Kept for source compatibility; with the top address bar removed, focuses the side panel container.
    public func focusAddressField() {
        window?.makeFirstResponder(self)
    }

    // MARK: - Esc Hardware Takeover

    public override func cancelOperation(_ sender: Any?) {
        delegate?.sidePanelRailViewDidTriggerEmergencyCancel(self)
    }

    public override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            delegate?.sidePanelRailViewDidTriggerEmergencyCancel(self)
            return
        }
        super.keyDown(with: event)
    }

    // MARK: - Programmatic Interaction Helpers (AppKit UI & Automated Tests)

    public func simulateCollapsedEdgeClick() {
        delegate?.sidePanelRailViewDidClickCollapsedEdge(self)
    }

    public func simulateAiReadToggleClick() {
        handleAiReadToggleClicked()
    }

    public func simulateAddressSubmit(_ rawInput: String) {
        delegate?.sidePanelRailView(self, didSubmitAddressInput: rawInput)
    }

    public func simulateExpandToggleClick() {
        handleExpandToggleClicked()
    }

    public func simulateCloseButtonClick() {
        handleCloseClicked()
    }

    public func simulateAddActiveTabClick() {
        handleAddActiveTabClicked()
    }

    public func simulateOraAIButtonClick() {
        handleOraAIClicked()
    }

    public func simulateMultiAiRelayButtonClick() {
        handleMultiAiRelayClicked()
    }

    public func simulateMcpBridgeButtonClick() {
        handleMcpBridgeClicked()
    }

    public func simulatePinnedAppClick(id: String) {
        guard let app = renderedPinnedApps.first(where: { $0.id == id }) else { return }
        delegate?.sidePanelRailView(self, didSelectPinnedApp: app)
    }

    public func simulateRemovePinnedApp(id: String) {
        guard let app = renderedPinnedApps.first(where: { $0.id == id }), !app.isBuiltIn else { return }
        delegate?.sidePanelRailView(self, didRequestRemovePinnedApp: app)
    }

    /// Test helper returning the context menu attached to a pinned app button (nil for built-in apps).
    public func contextMenuForPinnedApp(id: String) -> NSMenu? {
        pinnedAppButtonsByID[id]?.buildContextMenu()
    }

    // MARK: - Private Appearance Sync

    private func updateExpandToggleAppearance(isExpanded: Bool) {
        let symbol: String
        switch sidePosition {
        case .right:
            symbol = isExpanded ? "chevron.right" : "chevron.left"
        case .left:
            symbol = isExpanded ? "chevron.left" : "chevron.right"
        }
        let tooltip = isExpanded ? "收合側邊欄" : "展開側邊欄"
        currentExpandSymbolName = symbol
        expandToggleButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        expandToggleButton.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        expandToggleButton.toolTip = tooltip
        expandToggleButton.contentTintColor = .secondaryLabelColor
    }

    private func updateOraAIAppearance(isSelected: Bool) {
        oraAIButton.contentTintColor = isSelected ? .controlAccentColor : .secondaryLabelColor
        oraAIButton.layer?.backgroundColor = isSelected
            ? NSColor.controlAccentColor.withAlphaComponent(0.16).cgColor
            : NSColor.clear.cgColor
        oraAIButton.layer?.borderWidth = isSelected ? 0.75 : 0
        oraAIButton.layer?.borderColor = isSelected
            ? NSColor.controlAccentColor.withAlphaComponent(0.45).cgColor
            : NSColor.clear.cgColor
    }

    private func updateMultiAiRelayAppearance(isSelected: Bool) {
        multiAiRelayButton.contentTintColor = isSelected ? .controlAccentColor : .secondaryLabelColor
        multiAiRelayButton.layer?.backgroundColor = isSelected
            ? NSColor.controlAccentColor.withAlphaComponent(0.16).cgColor
            : NSColor.clear.cgColor
        multiAiRelayButton.layer?.borderWidth = isSelected ? 0.75 : 0
        multiAiRelayButton.layer?.borderColor = isSelected
            ? NSColor.controlAccentColor.withAlphaComponent(0.45).cgColor
            : NSColor.clear.cgColor
    }

    private func updateMcpBridgeAppearance() {
        if isMcpBridgeActive {
            mcpBridgeButton.image = NSImage(systemSymbolName: "bolt.horizontal.circle.fill", accessibilityDescription: "MCP 橋接運作中")
            mcpBridgeButton.contentTintColor = .systemGreen
            mcpBridgeButton.layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.16).cgColor
            mcpBridgeButton.layer?.borderWidth = 0.75
            mcpBridgeButton.layer?.borderColor = NSColor.systemGreen.withAlphaComponent(0.45).cgColor
            mcpBridgeButton.toolTip = isRemoteMcpActive
                ? "側邊欄網頁 AI ⇄ MCP 操控橋接已啟用（遠端 MCP 同步中）"
                : "側邊欄網頁 AI ⇄ MCP 操控橋接已啟用（本機 MCP）"
        } else if isRemoteMcpActive {
            mcpBridgeButton.image = NSImage(systemSymbolName: "bolt.horizontal.circle.fill", accessibilityDescription: "遠端 MCP 已就緒")
            mcpBridgeButton.contentTintColor = .controlAccentColor
            mcpBridgeButton.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
            mcpBridgeButton.layer?.borderWidth = 0.75
            mcpBridgeButton.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.35).cgColor
            mcpBridgeButton.toolTip = "遠端 MCP 已開啟 — 點擊讓側邊欄網頁 AI 直接操縱瀏覽器"
        } else if isMcpBridgeReady {
            mcpBridgeButton.image = NSImage(systemSymbolName: "bolt.horizontal.circle", accessibilityDescription: "本機 MCP 已就緒")
            mcpBridgeButton.contentTintColor = .labelColor
            mcpBridgeButton.layer?.backgroundColor = NSColor.clear.cgColor
            mcpBridgeButton.layer?.borderWidth = 0
            mcpBridgeButton.toolTip = "本機 MCP 已就緒 — 點擊讓側邊欄網頁 AI 直接操縱瀏覽器"
        } else {
            mcpBridgeButton.image = NSImage(systemSymbolName: "bolt.horizontal.circle", accessibilityDescription: "側邊欄 MCP 橋接")
            mcpBridgeButton.contentTintColor = .secondaryLabelColor
            mcpBridgeButton.layer?.backgroundColor = NSColor.clear.cgColor
            mcpBridgeButton.layer?.borderWidth = 0
            mcpBridgeButton.toolTip = "側邊欄網頁 AI ⇄ MCP 瀏覽器操控橋接（點擊設定或啟用）"
        }
        mcpBridgeButton.symbolConfiguration = .init(pointSize: 13.5, weight: .regular)
    }

    private func updateAiReadAppearance(enabled: Bool) {
        let symbol = enabled ? "eye" : "eye.slash"
        let tooltip = enabled ? "允許 AI 讀取側邊欄" : "禁止 AI 讀取側邊欄"
        let tint: NSColor = enabled ? .secondaryLabelColor : .tertiaryLabelColor

        railAiReadIndicator.state = enabled ? .on : .off
        railAiReadIndicator.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        railAiReadIndicator.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        railAiReadIndicator.contentTintColor = tint
        railAiReadIndicator.toolTip = tooltip
        railAiReadIndicator.layer?.backgroundColor = NSColor.clear.cgColor
        railAiReadIndicator.setAccessibilityValue(enabled ? "on" : "off")
    }

    private func updateErrorBanner(message: String?) {
        let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            errorBannerLabel.stringValue = ""
            errorBannerView.isHidden = true
            errorBannerHeightConstraint.constant = 0
        } else {
            errorBannerLabel.stringValue = trimmed
            errorBannerView.isHidden = false
            errorBannerHeightConstraint.constant = 24
        }
    }

    private func syncPinnedAppButtons(apps: [SidePanelPinnedApp], activeAppID: String?) {
        railTopSeparator.isHidden = apps.isEmpty
        if renderedPinnedApps != apps {
            for view in pinnedAppsStack.arrangedSubviews {
                pinnedAppsStack.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            pinnedAppButtonsByID.removeAll()

            for (index, app) in apps.enumerated() {
                let button = SidePanelPinnedAppButton(app: app)
                button.isBordered = false
                button.wantsLayer = true
                button.layer?.cornerRadius = 8
                button.imageScaling = .scaleProportionallyDown
                button.toolTip = app.title
                button.tag = index
                button.target = self
                button.action = #selector(handlePinnedAppClicked(_:))
                button.translatesAutoresizingMaskIntoConstraints = false
                button.setAccessibilityIdentifier("prism.sidePanel.pinnedApp.\(app.id)")
                button.onRequestRemove = { [weak self] removedApp in
                    guard let self else { return }
                    self.delegate?.sidePanelRailView(self, didRequestRemovePinnedApp: removedApp)
                }

                applyFallbackSymbol(to: button, app: app)
                loadFaviconIfNeeded(for: app, into: button)

                NSLayoutConstraint.activate([
                    button.widthAnchor.constraint(equalToConstant: 32),
                    button.heightAnchor.constraint(equalToConstant: 32),
                ])

                pinnedAppsStack.addArrangedSubview(button)
                pinnedAppButtonsByID[app.id] = button
            }
            renderedPinnedApps = apps
        }

        for app in apps {
            guard let button = pinnedAppButtonsByID[app.id] else { continue }
            let isSelected = (app.id == activeAppID)
            button.contentTintColor = isSelected ? .controlAccentColor : .secondaryLabelColor
            button.layer?.backgroundColor = isSelected
                ? NSColor.controlAccentColor.withAlphaComponent(0.16).cgColor
                : NSColor.clear.cgColor
            button.layer?.borderWidth = isSelected ? 0.75 : 0
            button.layer?.borderColor = isSelected
                ? NSColor.controlAccentColor.withAlphaComponent(0.45).cgColor
                : NSColor.clear.cgColor
        }
    }

    private func applyFallbackSymbol(to button: SidePanelPinnedAppButton, app: SidePanelPinnedApp) {
        let base = NSImage(systemSymbolName: app.symbolName, accessibilityDescription: app.title)
            ?? NSImage(systemSymbolName: "globe", accessibilityDescription: app.title)
        button.image = base
        button.symbolConfiguration = .init(pointSize: 14, weight: .regular)
    }

    private func loadFaviconIfNeeded(for app: SidePanelPinnedApp, into button: SidePanelPinnedAppButton) {
        let candidateURL = resolvedFaviconURL(for: app)
        guard let candidateURL else { return }

        if let cached = faviconCache.cachedImage(for: candidateURL) {
            button.symbolConfiguration = nil
            button.image = Self.sizedFavicon(cached)
            return
        }

        let appID = app.id
        faviconCache.loadImage(for: candidateURL) { [weak self, weak button] image in
            guard let self, let button, let image else { return }
            guard self.pinnedAppButtonsByID[appID] === button else { return }
            button.symbolConfiguration = nil
            button.image = Self.sizedFavicon(image)
        }
    }

    private func resolvedFaviconURL(for app: SidePanelPinnedApp) -> String? {
        if let explicit = app.faviconURL, !explicit.isEmpty {
            return explicit
        }
        guard !app.isBuiltIn,
              let parsed = URL(string: app.url),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsed.host, !host.isEmpty
        else {
            return nil
        }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = parsed.port
        components.path = "/favicon.ico"
        return components.string
    }

    private static func sizedFavicon(_ image: NSImage) -> NSImage {
        let copy = (image.copy() as? NSImage) ?? image
        copy.size = NSSize(width: 16, height: 16)
        copy.isTemplate = false
        return copy
    }

    // MARK: - Button Actions

    @objc private func handleOraAIClicked() {
        delegate?.sidePanelRailViewDidClickOraAI(self)
    }

    @objc private func handleMultiAiRelayClicked() {
        delegate?.sidePanelRailViewDidClickMultiAiRelay(self)
    }

    @objc private func handleMcpBridgeClicked() {
        delegate?.sidePanelRailView(self, didClickMcpBridgeButton: mcpBridgeButton)
    }

    @objc private func handleAddActiveTabClicked() {
        delegate?.sidePanelRailViewDidClickAddActiveTab(self)
    }

    @objc private func handleExpandToggleClicked() {
        delegate?.sidePanelRailViewDidToggleExpand(self)
    }

    @objc private func handlePinnedAppClicked(_ sender: NSButton) {
        let index = sender.tag
        guard renderedPinnedApps.indices.contains(index) else { return }
        delegate?.sidePanelRailView(self, didSelectPinnedApp: renderedPinnedApps[index])
    }

    @objc private func handleAiReadToggleClicked() {
        delegate?.sidePanelRailView(self, didToggleAiRead: !currentState.isAiReadEnabled)
    }

    @objc private func handleCloseClicked() {
        delegate?.sidePanelRailViewDidRequestClose(self)
    }

    @objc private func handleDismissErrorBannerClicked() {
        delegate?.sidePanelRailViewDidDismissErrorBanner(self)
    }
}

// MARK: - Private Pure AppKit Helper Views

/// Flipped document view so `pinnedAppsStack` stays top-aligned inside `NSScrollView`.
@MainActor
private final class FlippedClipDocumentView: NSView {
    override var isFlipped: Bool {
        true
    }
}

/// Pinned website icon button supporting a right-click context menu for removing custom entries.
@MainActor
private final class SidePanelPinnedAppButton: NSButton {
    let app: SidePanelPinnedApp
    var onRequestRemove: ((SidePanelPinnedApp) -> Void)?

    init(app: SidePanelPinnedApp) {
        self.app = app
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        buildContextMenu()
    }

    func buildContextMenu() -> NSMenu? {
        guard !app.isBuiltIn else { return nil }
        let menu = NSMenu(title: app.title)
        let removeItem = NSMenuItem(
            title: "從側邊欄移除",
            action: #selector(handleRemoveMenuItemClicked),
            keyEquivalent: ""
        )
        removeItem.target = self
        menu.addItem(removeItem)
        return menu
    }

    @objc private func handleRemoveMenuItemClicked() {
        onRequestRemove?(app)
    }
}

/// Interactive drag handle on the leading edge of the Side Panel content pane.
@MainActor
private final class SidePanelResizeHandleView: NSView {
    var onDragBegan: (() -> Void)?
    var onDragDeltaX: ((CGFloat) -> Void)?
    private var dragOriginX: CGFloat?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) {
        dragOriginX = event.locationInWindow.x
        onDragBegan?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragOriginX else { return }
        let deltaX = event.locationInWindow.x - dragOriginX
        onDragDeltaX?(deltaX)
    }

    override func mouseUp(with event: NSEvent) {
        dragOriginX = nil
    }
}

/// Strictly opaque backing surface for the Side Panel content pane and its CEF / Ora AI slots
/// so macOS behind-window `.sidebar` vibrancy never penetrates embedded content.
@MainActor
private final class OpaqueSidePanelSurfaceView: NSView {
    private let darkRed: CGFloat
    private let darkGreen: CGFloat
    private let darkBlue: CGFloat

    override var isOpaque: Bool {
        true
    }

    override var allowsVibrancy: Bool {
        false
    }

    override var wantsUpdateLayer: Bool {
        true
    }

    init(darkRed: CGFloat, darkGreen: CGFloat, darkBlue: CGFloat, frame frameRect: NSRect = .zero) {
        self.darkRed = darkRed
        self.darkGreen = darkGreen
        self.darkBlue = darkBlue
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.isOpaque = true
        applyOpaqueSurfaceColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func updateLayer() {
        applyOpaqueSurfaceColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyOpaqueSurfaceColor()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyOpaqueSurfaceColor()
        needsDisplay = true
    }

    private func applyOpaqueSurfaceColor() {
        guard let layer else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let surfaceColor = isDark
            ? NSColor(srgbRed: darkRed, green: darkGreen, blue: darkBlue, alpha: 1.0)
            : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        layer.isOpaque = true
        layer.backgroundColor = surfaceColor.cgColor
    }
}
