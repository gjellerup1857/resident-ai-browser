import AppKit

// ============================================================================
// Project Prism for macOS — Pure Native AppKit 44px Side Panel Rail View
// ============================================================================
// Pure Swift 6 + AppKit (`NSView` + `NSVisualEffectView` `.sidebar`).
// Zero SwiftUI in main browser chrome, zero `WKWebView`, zero Electron.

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
}

/// Pure native AppKit view rendering the right-docked 44px Side Panel Rail,
/// 6px edge-collapse handle, compact URL + `Allow AI Read` header, and the isolated
/// CEF `NSView` web content host slot.
@MainActor
public final class SidePanelRailView: NSView, NSTextFieldDelegate {
    public weak var delegate: SidePanelRailViewDelegate?

    private let backgroundEffect = NSVisualEffectView()
    private let leadingBorder = NSBox()

    // 1. 6px right-edge collapsed handle
    private let collapsedEdgeView = CollapsedEdgeHandleView()

    // 2. 44px right-docked permanent icon rail
    private let railBarView = NSView()
    private let railLeadingSeparator = NSBox()
    private let expandToggleButton = NSButton()
    private let collapseToEdgeButton = NSButton()
    private let pinnedAppsStack = NSStackView()
    private let railAiReadIndicator = NSButton()
    private let railCloseButton = NSButton()

    // 3. Resizable independent web content pane (280...640pt)
    private let contentPaneView = NSView()
    private let resizeHandleView = SidePanelResizeHandleView()
    private let headerBarView = NSView()
    private let backButton = NSButton()
    private let forwardButton = NSButton()
    private let reloadButton = NSButton()
    private let addressContainer = NSView()
    private let addressField = SidePanelAddressTextField()
    private let blockedCountLabel = NSTextField(labelWithString: "")
    private let aiReadToggleButton = NSButton()
    private let headerCloseButton = NSButton()
    private let headerBottomSeparator = NSBox()
    private let errorBannerView = NSView()
    private let errorBannerLabel = NSTextField(labelWithString: "")

    /// Dedicated native container hosting the independent CEF `PrismCefHostView` (`NSView`).
    public let webContentHostSlot = NSView()

    private var totalWidthConstraint: NSLayoutConstraint!
    private var contentPaneWidthConstraint: NSLayoutConstraint!
    private var errorBannerHeightConstraint: NSLayoutConstraint!

    private var pinnedAppButtonsByID: [String: NSButton] = [:]
    private var renderedPinnedApps: [SidePanelPinnedApp] = []
    private var currentState = SidePanelState()
    private var dragStartContentWidth: CGFloat = SidePanelMetrics.defaultContentWidth
    private weak var hostedWebView: NSView?

    // MARK: - Inspectable Read-Only Properties

    public var currentWidthConstant: CGFloat {
        totalWidthConstraint.constant
    }

    public var isCollapsedEdgeVisible: Bool {
        !isHidden && !collapsedEdgeView.isHidden
    }

    public var isRailVisible: Bool {
        !isHidden && !railBarView.isHidden
    }

    public var isContentPaneVisible: Bool {
        !isHidden && !contentPaneView.isHidden
    }

    public var addressText: String {
        addressField.stringValue
    }

    public var isAiReadToggleOn: Bool {
        aiReadToggleButton.state == .on
    }

    public var aiReadButtonTitle: String {
        aiReadToggleButton.title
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

    public var renderedPinnedAppCount: Int {
        renderedPinnedApps.count
    }

    // MARK: - Init

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupHierarchy()
        apply(SidePanelState(), animated: false)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: - View Hierarchy Setup (Pure AppKit + NSVisualEffectView .sidebar)

    private func setupHierarchy() {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = true
        setAccessibilityIdentifier("prism.sidePanel.root")

        totalWidthConstraint = widthAnchor.constraint(equalToConstant: 0)
        totalWidthConstraint.priority = .required
        totalWidthConstraint.isActive = true

        backgroundEffect.material = .sidebar
        backgroundEffect.blendingMode = .behindWindow
        backgroundEffect.state = .followsWindowActiveState
        backgroundEffect.wantsLayer = true
        backgroundEffect.layer?.masksToBounds = true
        backgroundEffect.translatesAutoresizingMaskIntoConstraints = false
        addSubview(backgroundEffect)

        leadingBorder.boxType = .separator
        leadingBorder.translatesAutoresizingMaskIntoConstraints = false
        backgroundEffect.addSubview(leadingBorder)

        setupCollapsedEdgeView()
        setupRailBarView()
        setupContentPaneView()

        // Using trailing-anchored fixed widths prevents AutoLayout constraint conflicts
        // whenever `totalWidthConstraint` animates between 0, 6, 44, and 44 + contentWidth.
        let collapsedWidth = collapsedEdgeView.widthAnchor.constraint(
            equalToConstant: SidePanelMetrics.collapsedEdgeWidth
        )
        collapsedWidth.priority = .defaultHigh

        let railWidth = railBarView.widthAnchor.constraint(
            equalToConstant: SidePanelMetrics.railWidth
        )
        railWidth.priority = .defaultHigh

        contentPaneWidthConstraint = contentPaneView.widthAnchor.constraint(
            equalToConstant: SidePanelMetrics.defaultContentWidth
        )
        contentPaneWidthConstraint.priority = .defaultHigh

        NSLayoutConstraint.activate([
            backgroundEffect.leadingAnchor.constraint(equalTo: leadingAnchor),
            backgroundEffect.trailingAnchor.constraint(equalTo: trailingAnchor),
            backgroundEffect.topAnchor.constraint(equalTo: topAnchor),
            backgroundEffect.bottomAnchor.constraint(equalTo: bottomAnchor),

            leadingBorder.leadingAnchor.constraint(equalTo: backgroundEffect.leadingAnchor),
            leadingBorder.topAnchor.constraint(equalTo: backgroundEffect.topAnchor),
            leadingBorder.bottomAnchor.constraint(equalTo: backgroundEffect.bottomAnchor),
            leadingBorder.widthAnchor.constraint(equalToConstant: 1),

            // 6px right-edge collapsed handle
            collapsedEdgeView.trailingAnchor.constraint(equalTo: backgroundEffect.trailingAnchor),
            collapsedEdgeView.topAnchor.constraint(equalTo: backgroundEffect.topAnchor),
            collapsedEdgeView.bottomAnchor.constraint(equalTo: backgroundEffect.bottomAnchor),
            collapsedWidth,

            // 44px right-docked permanent rail
            railBarView.trailingAnchor.constraint(equalTo: backgroundEffect.trailingAnchor),
            railBarView.topAnchor.constraint(equalTo: backgroundEffect.topAnchor),
            railBarView.bottomAnchor.constraint(equalTo: backgroundEffect.bottomAnchor),
            railWidth,

            // Resizable content pane immediately to the left of the 44px rail
            contentPaneView.trailingAnchor.constraint(equalTo: railBarView.leadingAnchor),
            contentPaneView.topAnchor.constraint(equalTo: backgroundEffect.topAnchor),
            contentPaneView.bottomAnchor.constraint(equalTo: backgroundEffect.bottomAnchor),
            contentPaneWidthConstraint,
        ])
    }

    private func setupCollapsedEdgeView() {
        collapsedEdgeView.translatesAutoresizingMaskIntoConstraints = false
        collapsedEdgeView.toolTip = "Click to expand Side Panel"
        collapsedEdgeView.setAccessibilityIdentifier("prism.sidePanel.collapsedEdgeHandle")
        collapsedEdgeView.onActivate = { [weak self] in
            guard let self else { return }
            self.delegate?.sidePanelRailViewDidClickCollapsedEdge(self)
        }
        backgroundEffect.addSubview(collapsedEdgeView)
    }

    private func setupRailBarView() {
        railBarView.translatesAutoresizingMaskIntoConstraints = false
        railBarView.setAccessibilityIdentifier("prism.sidePanel.rail44")
        backgroundEffect.addSubview(railBarView)

        railLeadingSeparator.boxType = .separator
        railLeadingSeparator.translatesAutoresizingMaskIntoConstraints = false
        railBarView.addSubview(railLeadingSeparator)

        configureRailIconButton(
            expandToggleButton,
            symbol: "sidebar.right",
            tooltip: "Expand or Collapse Side Panel Content",
            accessibilityID: "prism.sidePanel.expandToggle",
            action: #selector(handleExpandToggleClicked)
        )

        configureRailIconButton(
            collapseToEdgeButton,
            symbol: "chevron.right.to.line",
            tooltip: "Collapse Side Panel to 6px Edge",
            accessibilityID: "prism.sidePanel.collapseEdgeButton",
            action: #selector(handleCollapseToEdgeClicked)
        )

        pinnedAppsStack.orientation = .vertical
        pinnedAppsStack.alignment = .centerX
        pinnedAppsStack.distribution = .gravityAreas
        pinnedAppsStack.spacing = 8
        pinnedAppsStack.translatesAutoresizingMaskIntoConstraints = false

        configureRailIconButton(
            railAiReadIndicator,
            symbol: "sparkles",
            tooltip: "Toggle Allow AI Read for @sidepanel",
            accessibilityID: "prism.sidePanel.railAiReadButton",
            action: #selector(handleAiReadToggleClicked)
        )

        configureRailIconButton(
            railCloseButton,
            symbol: "power",
            tooltip: "Close Side Panel & Release Memory",
            accessibilityID: "prism.sidePanel.railCloseButton",
            action: #selector(handleCloseClicked)
        )

        railBarView.addSubview(expandToggleButton)
        railBarView.addSubview(collapseToEdgeButton)
        railBarView.addSubview(pinnedAppsStack)
        railBarView.addSubview(railAiReadIndicator)
        railBarView.addSubview(railCloseButton)

        NSLayoutConstraint.activate([
            railLeadingSeparator.leadingAnchor.constraint(equalTo: railBarView.leadingAnchor),
            railLeadingSeparator.topAnchor.constraint(equalTo: railBarView.topAnchor),
            railLeadingSeparator.bottomAnchor.constraint(equalTo: railBarView.bottomAnchor),
            railLeadingSeparator.widthAnchor.constraint(equalToConstant: 1),

            expandToggleButton.centerXAnchor.constraint(equalTo: railBarView.centerXAnchor),
            expandToggleButton.topAnchor.constraint(equalTo: railBarView.topAnchor, constant: 10),
            expandToggleButton.widthAnchor.constraint(equalToConstant: 30),
            expandToggleButton.heightAnchor.constraint(equalToConstant: 30),

            collapseToEdgeButton.centerXAnchor.constraint(equalTo: railBarView.centerXAnchor),
            collapseToEdgeButton.topAnchor.constraint(equalTo: expandToggleButton.bottomAnchor, constant: 6),
            collapseToEdgeButton.widthAnchor.constraint(equalToConstant: 30),
            collapseToEdgeButton.heightAnchor.constraint(equalToConstant: 26),

            pinnedAppsStack.leadingAnchor.constraint(equalTo: railBarView.leadingAnchor, constant: 4),
            pinnedAppsStack.trailingAnchor.constraint(equalTo: railBarView.trailingAnchor, constant: -4),
            pinnedAppsStack.topAnchor.constraint(equalTo: collapseToEdgeButton.bottomAnchor, constant: 12),

            railCloseButton.centerXAnchor.constraint(equalTo: railBarView.centerXAnchor),
            railCloseButton.bottomAnchor.constraint(equalTo: railBarView.bottomAnchor, constant: -10),
            railCloseButton.widthAnchor.constraint(equalToConstant: 30),
            railCloseButton.heightAnchor.constraint(equalToConstant: 28),

            railAiReadIndicator.centerXAnchor.constraint(equalTo: railBarView.centerXAnchor),
            railAiReadIndicator.bottomAnchor.constraint(equalTo: railCloseButton.topAnchor, constant: -8),
            railAiReadIndicator.widthAnchor.constraint(equalToConstant: 30),
            railAiReadIndicator.heightAnchor.constraint(equalToConstant: 28),
        ])
    }

    private func setupContentPaneView() {
        contentPaneView.translatesAutoresizingMaskIntoConstraints = false
        contentPaneView.setAccessibilityIdentifier("prism.sidePanel.contentPane")
        backgroundEffect.addSubview(contentPaneView)

        resizeHandleView.translatesAutoresizingMaskIntoConstraints = false
        resizeHandleView.toolTip = "Drag to resize Side Panel (280–640pt)"
        resizeHandleView.onDragBegan = { [weak self] in
            guard let self else { return }
            self.dragStartContentWidth = self.currentState.contentWidth
        }
        resizeHandleView.onDragDeltaX = { [weak self] deltaX in
            guard let self else { return }
            // Dragging left (negative deltaX) widens the right-docked content pane.
            let proposed = SidePanelMetrics.clampedContentWidth(self.dragStartContentWidth - deltaX)
            self.delegate?.sidePanelRailView(self, didResizeContentWidth: proposed)
        }

        headerBarView.translatesAutoresizingMaskIntoConstraints = false
        setupCompactHeaderBar()

        headerBottomSeparator.boxType = .separator
        headerBottomSeparator.translatesAutoresizingMaskIntoConstraints = false

        errorBannerView.wantsLayer = true
        errorBannerView.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.14).cgColor
        errorBannerView.isHidden = true
        errorBannerView.translatesAutoresizingMaskIntoConstraints = false
        errorBannerView.setAccessibilityIdentifier("prism.sidePanel.errorBanner")

        errorBannerLabel.font = .systemFont(ofSize: 11, weight: .medium)
        errorBannerLabel.textColor = .systemRed
        errorBannerLabel.lineBreakMode = .byTruncatingTail
        errorBannerLabel.translatesAutoresizingMaskIntoConstraints = false
        errorBannerView.addSubview(errorBannerLabel)

        webContentHostSlot.translatesAutoresizingMaskIntoConstraints = false
        webContentHostSlot.wantsLayer = true
        webContentHostSlot.setAccessibilityIdentifier("prism.sidePanel.webContentHostSlot")

        contentPaneView.addSubview(resizeHandleView)
        contentPaneView.addSubview(headerBarView)
        contentPaneView.addSubview(headerBottomSeparator)
        contentPaneView.addSubview(errorBannerView)
        contentPaneView.addSubview(webContentHostSlot)

        errorBannerHeightConstraint = errorBannerView.heightAnchor.constraint(equalToConstant: 0)

        NSLayoutConstraint.activate([
            resizeHandleView.leadingAnchor.constraint(equalTo: contentPaneView.leadingAnchor),
            resizeHandleView.topAnchor.constraint(equalTo: contentPaneView.topAnchor),
            resizeHandleView.bottomAnchor.constraint(equalTo: contentPaneView.bottomAnchor),
            resizeHandleView.widthAnchor.constraint(equalToConstant: 5),

            headerBarView.leadingAnchor.constraint(equalTo: resizeHandleView.trailingAnchor),
            headerBarView.trailingAnchor.constraint(equalTo: contentPaneView.trailingAnchor),
            headerBarView.topAnchor.constraint(equalTo: contentPaneView.topAnchor),
            headerBarView.heightAnchor.constraint(equalToConstant: 38),

            headerBottomSeparator.leadingAnchor.constraint(equalTo: resizeHandleView.trailingAnchor),
            headerBottomSeparator.trailingAnchor.constraint(equalTo: contentPaneView.trailingAnchor),
            headerBottomSeparator.topAnchor.constraint(equalTo: headerBarView.bottomAnchor),
            headerBottomSeparator.heightAnchor.constraint(equalToConstant: 1),

            errorBannerView.leadingAnchor.constraint(equalTo: resizeHandleView.trailingAnchor),
            errorBannerView.trailingAnchor.constraint(equalTo: contentPaneView.trailingAnchor),
            errorBannerView.topAnchor.constraint(equalTo: headerBottomSeparator.bottomAnchor),
            errorBannerHeightConstraint,

            errorBannerLabel.leadingAnchor.constraint(equalTo: errorBannerView.leadingAnchor, constant: 8),
            errorBannerLabel.trailingAnchor.constraint(equalTo: errorBannerView.trailingAnchor, constant: -8),
            errorBannerLabel.centerYAnchor.constraint(equalTo: errorBannerView.centerYAnchor),

            webContentHostSlot.leadingAnchor.constraint(equalTo: resizeHandleView.trailingAnchor),
            webContentHostSlot.trailingAnchor.constraint(equalTo: contentPaneView.trailingAnchor),
            webContentHostSlot.topAnchor.constraint(equalTo: errorBannerView.bottomAnchor),
            webContentHostSlot.bottomAnchor.constraint(equalTo: contentPaneView.bottomAnchor),
        ])
    }

    private func setupCompactHeaderBar() {
        configureCompactButton(
            backButton,
            symbol: "chevron.left",
            tooltip: "Side Panel Back",
            accessibilityID: "prism.sidePanel.backButton",
            action: #selector(handleBackClicked)
        )
        configureCompactButton(
            forwardButton,
            symbol: "chevron.right",
            tooltip: "Side Panel Forward",
            accessibilityID: "prism.sidePanel.forwardButton",
            action: #selector(handleForwardClicked)
        )
        configureCompactButton(
            reloadButton,
            symbol: "arrow.clockwise",
            tooltip: "Reload Side Panel",
            accessibilityID: "prism.sidePanel.reloadButton",
            action: #selector(handleReloadClicked)
        )

        addressContainer.wantsLayer = true
        addressContainer.layer?.cornerRadius = 6
        addressContainer.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.75).cgColor
        addressContainer.layer?.borderWidth = 0.75
        addressContainer.layer?.borderColor = NSColor.separatorColor.cgColor
        addressContainer.translatesAutoresizingMaskIntoConstraints = false

        addressField.isBordered = false
        addressField.drawsBackground = false
        addressField.focusRingType = .none
        addressField.font = .systemFont(ofSize: 11.5)
        addressField.placeholderString = "Side panel URL"
        addressField.lineBreakMode = .byTruncatingTail
        addressField.usesSingleLineMode = true
        addressField.delegate = self
        addressField.translatesAutoresizingMaskIntoConstraints = false
        addressField.setAccessibilityIdentifier("prism.sidePanel.addressField")
        addressField.onEscapePressed = { [weak self] in
            guard let self else { return }
            self.delegate?.sidePanelRailViewDidTriggerEmergencyCancel(self)
        }

        blockedCountLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        blockedCountLabel.textColor = .secondaryLabelColor
        blockedCountLabel.isHidden = true
        blockedCountLabel.translatesAutoresizingMaskIntoConstraints = false
        blockedCountLabel.setAccessibilityIdentifier("prism.sidePanel.blockedCount")

        addressContainer.addSubview(addressField)
        addressContainer.addSubview(blockedCountLabel)

        aiReadToggleButton.wantsLayer = true
        aiReadToggleButton.isBordered = false
        aiReadToggleButton.setButtonType(.toggle)
        aiReadToggleButton.imagePosition = .imageLeading
        aiReadToggleButton.font = .systemFont(ofSize: 10.5, weight: .semibold)
        aiReadToggleButton.layer?.cornerRadius = 6
        aiReadToggleButton.target = self
        aiReadToggleButton.action = #selector(handleAiReadToggleClicked)
        aiReadToggleButton.toolTip = "Allow AI Read for @sidepanel"
        aiReadToggleButton.translatesAutoresizingMaskIntoConstraints = false
        aiReadToggleButton.setAccessibilityIdentifier("prism.sidePanel.allowAiReadToggle")

        configureCompactButton(
            headerCloseButton,
            symbol: "xmark",
            tooltip: "Close Side Panel & Free RAM",
            accessibilityID: "prism.sidePanel.closeButton",
            action: #selector(handleCloseClicked)
        )

        headerBarView.addSubview(backButton)
        headerBarView.addSubview(forwardButton)
        headerBarView.addSubview(reloadButton)
        headerBarView.addSubview(addressContainer)
        headerBarView.addSubview(aiReadToggleButton)
        headerBarView.addSubview(headerCloseButton)

        NSLayoutConstraint.activate([
            backButton.leadingAnchor.constraint(equalTo: headerBarView.leadingAnchor, constant: 4),
            backButton.centerYAnchor.constraint(equalTo: headerBarView.centerYAnchor),
            backButton.widthAnchor.constraint(equalToConstant: 20),
            backButton.heightAnchor.constraint(equalToConstant: 22),

            forwardButton.leadingAnchor.constraint(equalTo: backButton.trailingAnchor, constant: 1),
            forwardButton.centerYAnchor.constraint(equalTo: headerBarView.centerYAnchor),
            forwardButton.widthAnchor.constraint(equalToConstant: 20),
            forwardButton.heightAnchor.constraint(equalToConstant: 22),

            reloadButton.leadingAnchor.constraint(equalTo: forwardButton.trailingAnchor, constant: 1),
            reloadButton.centerYAnchor.constraint(equalTo: headerBarView.centerYAnchor),
            reloadButton.widthAnchor.constraint(equalToConstant: 20),
            reloadButton.heightAnchor.constraint(equalToConstant: 22),

            addressContainer.leadingAnchor.constraint(equalTo: reloadButton.trailingAnchor, constant: 4),
            addressContainer.centerYAnchor.constraint(equalTo: headerBarView.centerYAnchor),
            addressContainer.heightAnchor.constraint(equalToConstant: 24),
            addressContainer.trailingAnchor.constraint(equalTo: aiReadToggleButton.leadingAnchor, constant: -6),

            addressField.leadingAnchor.constraint(equalTo: addressContainer.leadingAnchor, constant: 6),
            addressField.centerYAnchor.constraint(equalTo: addressContainer.centerYAnchor),
            addressField.trailingAnchor.constraint(equalTo: blockedCountLabel.leadingAnchor, constant: -4),

            blockedCountLabel.trailingAnchor.constraint(equalTo: addressContainer.trailingAnchor, constant: -5),
            blockedCountLabel.centerYAnchor.constraint(equalTo: addressContainer.centerYAnchor),

            aiReadToggleButton.trailingAnchor.constraint(equalTo: headerCloseButton.leadingAnchor, constant: -4),
            aiReadToggleButton.centerYAnchor.constraint(equalTo: headerBarView.centerYAnchor),
            aiReadToggleButton.heightAnchor.constraint(equalToConstant: 22),
            aiReadToggleButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 78),

            headerCloseButton.trailingAnchor.constraint(equalTo: headerBarView.trailingAnchor, constant: -6),
            headerCloseButton.centerYAnchor.constraint(equalTo: headerBarView.centerYAnchor),
            headerCloseButton.widthAnchor.constraint(equalToConstant: 20),
            headerCloseButton.heightAnchor.constraint(equalToConstant: 22),
        ])
    }

    private func configureRailIconButton(
        _ button: NSButton,
        symbol: String,
        tooltip: String,
        accessibilityID: String,
        action: Selector
    ) {
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 7
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.symbolConfiguration = .init(pointSize: 13, weight: .medium)
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = tooltip
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setAccessibilityIdentifier(accessibilityID)
    }

    private func configureCompactButton(
        _ button: NSButton,
        symbol: String,
        tooltip: String,
        accessibilityID: String,
        action: Selector
    ) {
        button.isBordered = false
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = tooltip
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setAccessibilityIdentifier(accessibilityID)
    }

    // MARK: - State Application & WebContent Mounting

    public func apply(_ state: SidePanelState, animated: Bool) {
        currentState = state

        let renderedMode = state.effectiveRenderedMode
        let targetWidth = state.effectiveTotalWidth
        let clampedContentWidth = SidePanelMetrics.clampedContentWidth(state.contentWidth)

        let applyLayout: @MainActor () -> Void = {
            self.totalWidthConstraint.constant = targetWidth
            self.contentPaneWidthConstraint.constant = clampedContentWidth
            self.isHidden = !state.isVisuallyVisible
            self.collapsedEdgeView.isHidden = (renderedMode != .collapsedEdge)
            self.railBarView.isHidden = !(renderedMode == .railOnly || renderedMode == .expanded)
            self.contentPaneView.isHidden = (renderedMode != .expanded)
            self.leadingBorder.isHidden = !state.isVisuallyVisible
        }

        let shouldAnimate = animated
            && (window?.isVisible == true)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if shouldAnimate {
            PrismMotion.animate(duration: PrismMotion.fastDuration) {
                applyLayout()
                self.superview?.layoutSubtreeIfNeeded()
            }
        } else {
            applyLayout()
        }

        // Sync navigation controls & compact URL field
        backButton.isEnabled = state.canGoBack
        forwardButton.isEnabled = state.canGoForward
        reloadButton.image = NSImage(
            systemSymbolName: state.isLoading ? "xmark" : "arrow.clockwise",
            accessibilityDescription: state.isLoading ? "Stop" : "Reload"
        )
        if window?.firstResponder !== addressField.currentEditor() {
            addressField.stringValue = state.currentUrl ?? ""
        }

        if state.blockedRequestCount > 0 {
            blockedCountLabel.stringValue = "🛡\(state.blockedRequestCount)"
            blockedCountLabel.isHidden = false
        } else {
            blockedCountLabel.stringValue = ""
            blockedCountLabel.isHidden = true
        }

        updateAiReadAppearance(enabled: state.isAiReadEnabled)
        updateErrorBanner(message: state.lastNavigationErrorMessage)
        syncPinnedAppButtons(apps: state.pinnedApps, activeAppID: state.activePinnedAppID)

        expandToggleButton.contentTintColor = (renderedMode == .expanded)
            ? .controlAccentColor
            : .secondaryLabelColor
    }

    /// Mounts or clears the independent CEF `NSView` inside the side panel content slot.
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

    public func focusAddressField() {
        window?.makeFirstResponder(addressField)
        addressField.selectText(nil)
    }

    // MARK: - Programmatic Interaction Helpers (AppKit UI & Automated Tests)

    public func simulateCollapsedEdgeClick() {
        collapsedEdgeView.activate()
    }

    public func simulateAiReadToggleClick() {
        handleAiReadToggleClicked()
    }

    public func simulateAddressSubmit(_ rawInput: String) {
        addressField.stringValue = rawInput
        delegate?.sidePanelRailView(self, didSubmitAddressInput: rawInput)
    }

    // MARK: - Private Appearance Sync

    private func updateAiReadAppearance(enabled: Bool) {
        aiReadToggleButton.state = enabled ? .on : .off
        let label = enabled ? "AI Read: ON" : "AI Read: OFF"
        let symbol = enabled ? "sparkles" : "eye.slash"
        let tint: NSColor = enabled ? .systemGreen : .secondaryLabelColor
        let bg: NSColor = enabled
            ? NSColor.systemGreen.withAlphaComponent(0.18)
            : NSColor.quaternaryLabelColor.withAlphaComponent(0.25)

        aiReadToggleButton.title = label
        aiReadToggleButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        aiReadToggleButton.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
        aiReadToggleButton.contentTintColor = tint
        aiReadToggleButton.imageHugsTitle = true
        aiReadToggleButton.attributedTitle = NSAttributedString(
            string: label,
            attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
                .foregroundColor: tint,
            ]
        )
        aiReadToggleButton.layer?.backgroundColor = bg.cgColor
        aiReadToggleButton.layer?.borderWidth = 0.75
        aiReadToggleButton.layer?.borderColor = enabled
            ? NSColor.systemGreen.withAlphaComponent(0.55).cgColor
            : NSColor.separatorColor.cgColor
        aiReadToggleButton.setAccessibilityValue(enabled ? "on" : "off")

        railAiReadIndicator.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        railAiReadIndicator.contentTintColor = tint
        railAiReadIndicator.layer?.backgroundColor = bg.cgColor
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
        if renderedPinnedApps != apps {
            for view in pinnedAppsStack.arrangedSubviews {
                pinnedAppsStack.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            pinnedAppButtonsByID.removeAll()

            for (index, app) in apps.enumerated() {
                let button = NSButton()
                button.isBordered = false
                button.wantsLayer = true
                button.layer?.cornerRadius = 8
                button.image = NSImage(systemSymbolName: app.symbolName, accessibilityDescription: app.title)
                    ?? NSImage(systemSymbolName: "globe", accessibilityDescription: app.title)
                button.symbolConfiguration = .init(pointSize: 14, weight: .medium)
                button.toolTip = "\(app.title) (\(app.url))"
                button.tag = index
                button.target = self
                button.action = #selector(handlePinnedAppClicked(_:))
                button.translatesAutoresizingMaskIntoConstraints = false
                button.setAccessibilityIdentifier("prism.sidePanel.pinnedApp.\(app.id)")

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

    // MARK: - NSTextFieldDelegate

    public func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            delegate?.sidePanelRailView(self, didSubmitAddressInput: addressField.stringValue)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            delegate?.sidePanelRailViewDidTriggerEmergencyCancel(self)
            return false
        }
        return false
    }

    // MARK: - Button Actions

    @objc private func handleExpandToggleClicked() {
        delegate?.sidePanelRailViewDidToggleExpand(self)
    }

    @objc private func handleCollapseToEdgeClicked() {
        delegate?.sidePanelRailViewDidToggleCollapse(self)
    }

    @objc private func handlePinnedAppClicked(_ sender: NSButton) {
        let index = sender.tag
        guard renderedPinnedApps.indices.contains(index) else { return }
        delegate?.sidePanelRailView(self, didSelectPinnedApp: renderedPinnedApps[index])
    }

    @objc private func handleBackClicked() {
        delegate?.sidePanelRailViewDidRequestBack(self)
    }

    @objc private func handleForwardClicked() {
        delegate?.sidePanelRailViewDidRequestForward(self)
    }

    @objc private func handleReloadClicked() {
        delegate?.sidePanelRailViewDidRequestReload(self)
    }

    @objc private func handleAiReadToggleClicked() {
        delegate?.sidePanelRailView(self, didToggleAiRead: !currentState.isAiReadEnabled)
    }

    @objc private func handleCloseClicked() {
        delegate?.sidePanelRailViewDidRequestClose(self)
    }
}

// MARK: - Private Pure AppKit Helper Views

/// 6px right-edge interactive strip that expands the Side Panel when clicked.
@MainActor
private final class CollapsedEdgeHandleView: NSView {
    var onActivate: (() -> Void)?
    private let gripIndicator = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor

        gripIndicator.wantsLayer = true
        gripIndicator.layer?.cornerRadius = 1.5
        gripIndicator.layer?.backgroundColor = NSColor.secondaryLabelColor.withAlphaComponent(0.65).cgColor
        gripIndicator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(gripIndicator)

        NSLayoutConstraint.activate([
            gripIndicator.centerXAnchor.constraint(equalTo: centerXAnchor),
            gripIndicator.centerYAnchor.constraint(equalTo: centerYAnchor),
            gripIndicator.widthAnchor.constraint(equalToConstant: 2.5),
            gripIndicator.heightAnchor.constraint(equalToConstant: 36),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func mouseDown(with event: NSEvent) {
        activate()
    }

    func activate() {
        onActivate?()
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

@MainActor
private final class SidePanelAddressTextField: NSTextField {
    var onEscapePressed: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        onEscapePressed?()
        super.cancelOperation(sender)
    }
}
