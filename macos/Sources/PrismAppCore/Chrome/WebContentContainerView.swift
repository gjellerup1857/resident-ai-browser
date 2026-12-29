import AppKit
import CefBridge

/// Hosts per-tab native CEF `NSView` instances with zero-recreation tab switching,
/// live CEF child-view frame & focus synchronization (`prism_cef_host_resize_view` /
/// `prism_cef_host_focus_view`), two-finger trackpad back/forward swipe support,
/// instant `Esc` agent takeover, and the 44px Native Side Panel Rail slot.
@MainActor
public final class WebContentContainerView: NSView {
    public var onSwipeBack: (() -> Void)?
    public var onSwipeForward: (() -> Void)?
    public var onEmergencyCancelAgent: (() -> Void)?

    private let primaryHostArea = OpaqueWebHostSurfaceView()
    private let pageStageArea = OpaqueWebHostSurfaceView()
    private let viewportCanvasArea = OpaqueWebHostSurfaceView()
    public let deviceEmulationToolbar = DeviceEmulationToolbarView()
    private var deviceToolbarHeightConstraint: NSLayoutConstraint?
    private var primaryHostFullFillConstraints: [NSLayoutConstraint] = []
    private var stageAndDevToolsConstraints: [NSLayoutConstraint] = []
    public private(set) var attachedDevToolsController: DevToolsPanelController?
    public private(set) var isDeviceEmulationActive: Bool = false
    private var activeDeviceEmulationState: DeviceEmulationState = .defaultState

    private var hostedViewsByTabID: [UUID: NSView] = [:]
    private var cefHandlesByTabID: [UUID: OpaquePointer] = [:]
    private var activeTabID: UUID?
    private var sidePanelSlot: SidePanelSlotProviding?
    private var sidePanelVerticalConstraints: [NSLayoutConstraint] = []
    private var horizontalLayoutConstraints: [NSLayoutConstraint] = []
    private var internalPageOverlayView: NSView?
    private var sidePanelOverlayWindow: SidePanelOverlayWindow?
    private var sidePanelOverlayConstraints: [NSLayoutConstraint] = []
    private var sidePanelOverlayConstraintsPosition: SidePanelPosition?
    private weak var observedOverlayParentWindow: NSWindow?
    private var overlayParentObservers: [NSObjectProtocol] = []

    /// Horizontal docking edge of the attached Side Panel Rail (`.right` default or `.left`).
    public private(set) var sidePanelPosition: SidePanelPosition = .right

    /// Whether a pure native in-tab overlay (`prism://newtab` or `prism://settings/*`) is currently mounted above CEF.
    public private(set) var isShowingInternalPage: Bool = false

    /// Diagnostic / testability counters verifying real C ABI resize & focus calls.
    public private(set) var resizeDispatchCount: Int = 0
    public private(set) var focusDispatchCount: Int = 0
    public private(set) var unfocusDispatchCount: Int = 0
    public private(set) var lastResizedSize: CGSize = .zero
    public private(set) var lastResizedTabID: UUID?
    public private(set) var lastFocusedTabID: UUID?

    public var hostedTabCount: Int {
        hostedViewsByTabID.count
    }

    public var primaryContentBounds: CGRect {
        primaryHostArea.bounds
    }

    public override var isOpaque: Bool {
        true
    }

    public override var allowsVibrancy: Bool {
        false
    }

    public override var wantsUpdateLayer: Bool {
        true
    }

    public override var acceptsFirstResponder: Bool {
        true
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupHierarchy()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setupHierarchy() {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.isOpaque = true
        applyOpaqueSurfaceColor()

        pageStageArea.translatesAutoresizingMaskIntoConstraints = false
        viewportCanvasArea.translatesAutoresizingMaskIntoConstraints = false
        deviceEmulationToolbar.translatesAutoresizingMaskIntoConstraints = false
        deviceEmulationToolbar.isHidden = true

        primaryHostArea.translatesAutoresizingMaskIntoConstraints = false

        addSubview(pageStageArea)
        pageStageArea.addSubview(deviceEmulationToolbar)
        pageStageArea.addSubview(viewportCanvasArea)
        viewportCanvasArea.addSubview(primaryHostArea)

        let toolbarHeight = deviceEmulationToolbar.heightAnchor.constraint(equalToConstant: 0)
        deviceToolbarHeightConstraint = toolbarHeight

        primaryHostFullFillConstraints = [
            primaryHostArea.leadingAnchor.constraint(equalTo: viewportCanvasArea.leadingAnchor),
            primaryHostArea.trailingAnchor.constraint(equalTo: viewportCanvasArea.trailingAnchor),
            primaryHostArea.topAnchor.constraint(equalTo: viewportCanvasArea.topAnchor),
            primaryHostArea.bottomAnchor.constraint(equalTo: viewportCanvasArea.bottomAnchor),
        ]

        NSLayoutConstraint.activate([
            deviceEmulationToolbar.leadingAnchor.constraint(equalTo: pageStageArea.leadingAnchor),
            deviceEmulationToolbar.trailingAnchor.constraint(equalTo: pageStageArea.trailingAnchor),
            deviceEmulationToolbar.topAnchor.constraint(equalTo: pageStageArea.topAnchor),
            toolbarHeight,

            viewportCanvasArea.leadingAnchor.constraint(equalTo: pageStageArea.leadingAnchor),
            viewportCanvasArea.trailingAnchor.constraint(equalTo: pageStageArea.trailingAnchor),
            viewportCanvasArea.topAnchor.constraint(equalTo: deviceEmulationToolbar.bottomAnchor),
            viewportCanvasArea.bottomAnchor.constraint(equalTo: pageStageArea.bottomAnchor),
        ])
        NSLayoutConstraint.activate(primaryHostFullFillConstraints)

        applyHorizontalLayoutConstraints()
    }

    public override func updateLayer() {
        applyOpaqueSurfaceColor()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyOpaqueSurfaceColor()
        needsDisplay = true
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            detachSidePanelFromOverlayWindow(reattachInline: false)
            unregisterOverlayParentWindowObservers()
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyOpaqueSurfaceColor()
        registerOverlayParentWindowObservers(for: window)
        syncSidePanelOverlayWindow()
        needsDisplay = true
    }

    private func applyOpaqueSurfaceColor() {
        guard let layer else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let surfaceColor = isDark
            ? NSColor(srgbRed: 0x20 / 255.0, green: 0x21 / 255.0, blue: 0x24 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        layer.isOpaque = true
        layer.backgroundColor = surfaceColor.cgColor
    }

    public override func layout() {
        super.layout()
        applyDeviceEmulationViewportFrameIfNeeded()
        syncActiveTabSizeIfNeeded(force: false)
        attachedDevToolsController?.handleHostResize()
        syncSidePanelOverlayWindow()
    }

    /// Mounts a tab's dedicated native CEF `NSView` into this window's isolated container.
    public func mountView(
        _ view: NSView,
        forTabID tabID: UUID,
        cefHandle: OpaquePointer? = nil,
        makeActive: Bool
    ) {
        if let previous = hostedViewsByTabID[tabID], previous !== view {
            previous.removeFromSuperview()
        }

        view.translatesAutoresizingMaskIntoConstraints = false
        if view.superview !== primaryHostArea {
            if let overlay = internalPageOverlayView, overlay.superview === primaryHostArea {
                primaryHostArea.addSubview(view, positioned: .below, relativeTo: overlay)
            } else {
                primaryHostArea.addSubview(view)
            }
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: primaryHostArea.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: primaryHostArea.trailingAnchor),
                view.topAnchor.constraint(equalTo: primaryHostArea.topAnchor),
                view.bottomAnchor.constraint(equalTo: primaryHostArea.bottomAnchor),
            ])
        }

        hostedViewsByTabID[tabID] = view
        if let cefHandle {
            cefHandlesByTabID[tabID] = cefHandle
        }

        if makeActive {
            showTab(tabID)
        } else {
            view.isHidden = true
        }
    }

    /// Updates or clears the `PrismCefHostHandle` associated with `tabID` (e.g. after hibernation wake).
    public func updateCefHandle(_ handle: OpaquePointer?, forTabID tabID: UUID) {
        if let handle {
            cefHandlesByTabID[tabID] = handle
        } else {
            cefHandlesByTabID.removeValue(forKey: tabID)
        }
    }

    /// Mounts or clears a pure native SwiftUI/AppKit internal page view (`prism://newtab` or `prism://settings/*`)
    /// directly over `primaryHostArea` without creating any `WKWebView`.
    public func showInternalPageView(_ view: NSView?) {
        guard let view else {
            internalPageOverlayView?.removeFromSuperview()
            internalPageOverlayView = nil
            isShowingInternalPage = false
            if let activeTabID {
                hostedViewsByTabID[activeTabID]?.isHidden = false
            }
            syncActiveTabSizeIfNeeded(force: true)
            syncSidePanelOverlayWindow()
            return
        }

        let isNewOverlay = (internalPageOverlayView !== view) || (view.superview !== primaryHostArea)
        if internalPageOverlayView !== view {
            internalPageOverlayView?.removeFromSuperview()
        }

        if view.superview !== primaryHostArea {
            view.translatesAutoresizingMaskIntoConstraints = false
            primaryHostArea.addSubview(view, positioned: .above, relativeTo: nil)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: primaryHostArea.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: primaryHostArea.trailingAnchor),
                view.topAnchor.constraint(equalTo: primaryHostArea.topAnchor),
                view.bottomAnchor.constraint(equalTo: primaryHostArea.bottomAnchor),
            ])
        }

        view.isHidden = false
        internalPageOverlayView = view
        let wasShowing = isShowingInternalPage
        isShowingInternalPage = true
        // Hide the active CEF host view so CEF Chrome Views child NSWindows order out cleanly
        // and never paint over `prism://newtab` or `prism://settings/*`.
        if let activeTabID {
            hostedViewsByTabID[activeTabID]?.isHidden = true
        }

        if isNewOverlay || !wasShowing {
            // Release embedded CEF focus so native SwiftUI search fields receive keyboard input cleanly.
            unfocusActiveTabView()
        }
    }

    /// Switches visible tab view without destroying sibling WebContents views, synchronizing
    /// CEF child-view geometry and First Responder focus immediately.
    public func showTab(_ tabID: UUID) {
        if let currentID = activeTabID, currentID != tabID {
            hostedViewsByTabID[currentID]?.isHidden = true
        }
        activeTabID = tabID
        hostedViewsByTabID[tabID]?.isHidden = isShowingInternalPage

        syncActiveTabSizeIfNeeded(force: true)
        if !isShowingInternalPage {
            focusActiveTabView()
        }
        syncSidePanelOverlayWindow()
    }

    /// Removes and detaches a closed or hibernated tab's `NSView` and handle from this window.
    public func unmountTab(_ tabID: UUID) {
        if let view = hostedViewsByTabID.removeValue(forKey: tabID) {
            view.removeFromSuperview()
        }
        cefHandlesByTabID.removeValue(forKey: tabID)
        if activeTabID == tabID {
            activeTabID = nil
        }
    }

    /// Attaches the 44px Native Side Panel Rail as a floating overlay above `primaryHostArea`
    /// so expanding the Side Panel drawer never shrinks or reflows the active webpage viewport.
    public func attachSidePanelSlot(_ provider: SidePanelSlotProviding?) {
        detachSidePanelFromOverlayWindow(reattachInline: false)
        NSLayoutConstraint.deactivate(sidePanelVerticalConstraints)
        sidePanelVerticalConstraints.removeAll()
        sidePanelSlot?.containerView.removeFromSuperview()
        sidePanelSlot = provider

        if let provider {
            mountSidePanelInline(provider.containerView)
        }

        applyHorizontalLayoutConstraints()
        needsLayout = true
        layoutSubtreeIfNeeded()
        syncActiveTabSizeIfNeeded(force: true)
        syncSidePanelOverlayWindow()
    }

    private func mountSidePanelInline(_ panelView: NSView) {
        NSLayoutConstraint.deactivate(sidePanelVerticalConstraints)
        sidePanelVerticalConstraints.removeAll()
        panelView.translatesAutoresizingMaskIntoConstraints = false
        panelView.wantsLayer = true
        if panelView.superview !== self {
            panelView.removeFromSuperview()
            addSubview(panelView, positioned: .above, relativeTo: pageStageArea)
        }
        applySidePanelOverlayShadow(to: panelView)
        sidePanelVerticalConstraints = [
            panelView.topAnchor.constraint(equalTo: topAnchor),
            panelView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ]
        NSLayoutConstraint.activate(sidePanelVerticalConstraints)
    }

    /// Attaches (or clears) the embedded Chromium `DevToolsPanelController` hosted directly
    /// alongside or beneath the webpage stage with zero `NSVisualEffectView`.
    public func attachDevToolsPanelController(_ controller: DevToolsPanelController?) {
        if let previous = attachedDevToolsController, previous !== controller {
            previous.containerView.removeFromSuperview()
        }
        attachedDevToolsController = controller
        if let controller {
            let dtView = controller.containerView
            dtView.translatesAutoresizingMaskIntoConstraints = false
            if dtView.superview !== self {
                dtView.removeFromSuperview()
                addSubview(dtView, positioned: .above, relativeTo: pageStageArea)
            }
        }
        applyHorizontalLayoutConstraints()
        needsLayout = true
        layoutSubtreeIfNeeded()
        syncActiveTabSizeIfNeeded(force: true)
        attachedDevToolsController?.handleHostResize()
        syncSidePanelOverlayWindow()
    }

    /// Recomputes stage & DevTools split constraints whenever dock mode, open state, or drag width changes.
    public func notifyDevToolsLayoutDidChange() {
        applyHorizontalLayoutConstraints()
        needsLayout = true
        layoutSubtreeIfNeeded()
        applyDeviceEmulationViewportFrameIfNeeded()
        syncActiveTabSizeIfNeeded(force: true)
        attachedDevToolsController?.handleHostResize()
        syncSidePanelOverlayWindow()
    }

    /// Toggles the 34pt native Device Emulation toolbar and centered mobile viewport framing.
    public func setDeviceEmulationActive(_ active: Bool, state: DeviceEmulationState? = nil) {
        isDeviceEmulationActive = active
        if let state {
            activeDeviceEmulationState = state
        }
        deviceEmulationToolbar.isHidden = !active
        deviceToolbarHeightConstraint?.constant = active ? DeviceEmulationToolbarView.toolbarHeight : 0

        if active {
            NSLayoutConstraint.deactivate(primaryHostFullFillConstraints)
            primaryHostArea.translatesAutoresizingMaskIntoConstraints = true
            primaryHostArea.autoresizingMask = []
            primaryHostArea.layer?.borderWidth = 1
            primaryHostArea.layer?.borderColor = NSColor.separatorColor.cgColor
            primaryHostArea.layer?.cornerRadius = 6
            primaryHostArea.layer?.masksToBounds = true
        } else {
            primaryHostArea.layer?.borderWidth = 0
            primaryHostArea.layer?.cornerRadius = 0
            primaryHostArea.layer?.masksToBounds = false
            primaryHostArea.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate(primaryHostFullFillConstraints)
        }

        needsLayout = true
        layoutSubtreeIfNeeded()
        applyDeviceEmulationViewportFrameIfNeeded()
        syncActiveTabSizeIfNeeded(force: true)
    }

    /// Updates the centered mobile viewport dimensions and zoom preview while Device Mode is active.
    public func updateDeviceEmulationState(_ state: DeviceEmulationState) {
        activeDeviceEmulationState = state
        if state.isEnabled != isDeviceEmulationActive {
            setDeviceEmulationActive(state.isEnabled, state: state)
            return
        }
        applyDeviceEmulationViewportFrameIfNeeded()
        syncActiveTabSizeIfNeeded(force: true)
    }

    private func applyDeviceEmulationViewportFrameIfNeeded() {
        guard isDeviceEmulationActive else { return }
        let canvasBounds = viewportCanvasArea.bounds
        guard canvasBounds.width > 1, canvasBounds.height > 1 else { return }
        let computed = DeviceEmulationCDPCommandBuilder.computeViewportFrame(
            in: canvasBounds,
            viewportWidth: CGFloat(activeDeviceEmulationState.width),
            viewportHeight: CGFloat(activeDeviceEmulationState.height),
            zoom: activeDeviceEmulationState.zoom
        )
        primaryHostArea.frame = computed.frame
        deviceEmulationToolbar.updateDisplayedEffectiveScale(computed.effectiveScale)
    }

    /// Updates whether the attached Side Panel Rail docks on the `.right` (default) or `.left` edge.
    public func setSidePanelPosition(_ position: SidePanelPosition) {
        guard sidePanelPosition != position else { return }
        sidePanelPosition = position
        if let panelView = sidePanelSlot?.containerView {
            applySidePanelOverlayShadow(to: panelView)
        }
        applyHorizontalLayoutConstraints()
        needsLayout = true
        layoutSubtreeIfNeeded()
        syncActiveTabSizeIfNeeded(force: true)
        syncSidePanelOverlayWindow()
    }

    private func applySidePanelOverlayShadow(to panelView: NSView) {
        panelView.wantsLayer = true
        guard let layer = panelView.layer else { return }
        layer.masksToBounds = false
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = 0.18
        layer.shadowRadius = 12
        layer.shadowOffset = CGSize(width: sidePanelPosition == .right ? -2 : 2, height: 0)
    }

    private func applyHorizontalLayoutConstraints() {
        NSLayoutConstraint.deactivate(horizontalLayoutConstraints)
        NSLayoutConstraint.deactivate(stageAndDevToolsConstraints)
        horizontalLayoutConstraints.removeAll()
        stageAndDevToolsConstraints.removeAll()

        let sidePanelInset: CGFloat
        var inlineSidePanelConstraints: [NSLayoutConstraint] = []
        if let slot = sidePanelSlot {
            let panelView = slot.containerView
            let isHostedInline = (panelView.superview === self)
            // Reserve the full visible Side Panel total width (`effectiveTotalWidth`: 0 when hidden,
            // 44 when rail-only, 44 + contentWidth when expanded) so the active webpage viewport
            // and docked DevTools resize cleanly alongside the Side Panel without overlap.
            sidePanelInset = (panelView.isHidden || !slot.isVisible)
                ? 0
                : max(0, resolvedSidePanelWidth(for: panelView))
            if isHostedInline {
                switch sidePanelPosition {
                case .right:
                    inlineSidePanelConstraints.append(panelView.trailingAnchor.constraint(equalTo: trailingAnchor))
                case .left:
                    inlineSidePanelConstraints.append(panelView.leadingAnchor.constraint(equalTo: leadingAnchor))
                }
            }
        } else {
            sidePanelInset = 0
        }

        let leadingOffset: CGFloat = (sidePanelPosition == .left) ? sidePanelInset : 0
        let trailingOffset: CGFloat = (sidePanelPosition == .right) ? -sidePanelInset : 0

        if let dtController = attachedDevToolsController,
           dtController.isOpen,
           dtController.dockMode != .undocked,
           dtController.containerView.superview === self
        {
            let dtView = dtController.containerView
            dtView.isHidden = false
            let thickness = dtController.preferredDockedThickness
            switch dtController.dockMode {
            case .right:
                stageAndDevToolsConstraints = [
                    pageStageArea.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingOffset),
                    pageStageArea.topAnchor.constraint(equalTo: topAnchor),
                    pageStageArea.bottomAnchor.constraint(equalTo: bottomAnchor),
                    pageStageArea.trailingAnchor.constraint(equalTo: dtView.leadingAnchor),

                    dtView.topAnchor.constraint(equalTo: topAnchor),
                    dtView.bottomAnchor.constraint(equalTo: bottomAnchor),
                    dtView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: trailingOffset),
                    dtView.widthAnchor.constraint(equalToConstant: thickness),
                ]
            case .bottom:
                stageAndDevToolsConstraints = [
                    pageStageArea.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingOffset),
                    pageStageArea.trailingAnchor.constraint(equalTo: trailingAnchor, constant: trailingOffset),
                    pageStageArea.topAnchor.constraint(equalTo: topAnchor),
                    pageStageArea.bottomAnchor.constraint(equalTo: dtView.topAnchor),

                    dtView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingOffset),
                    dtView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: trailingOffset),
                    dtView.bottomAnchor.constraint(equalTo: bottomAnchor),
                    dtView.heightAnchor.constraint(equalToConstant: thickness),
                ]
            case .undocked:
                break
            }
        } else {
            if let dtController = attachedDevToolsController, dtController.containerView.superview === self {
                dtController.containerView.isHidden = true
            }
            stageAndDevToolsConstraints = [
                pageStageArea.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingOffset),
                pageStageArea.trailingAnchor.constraint(equalTo: trailingAnchor, constant: trailingOffset),
                pageStageArea.topAnchor.constraint(equalTo: topAnchor),
                pageStageArea.bottomAnchor.constraint(equalTo: bottomAnchor),
            ]
        }

        horizontalLayoutConstraints = inlineSidePanelConstraints
        NSLayoutConstraint.activate(stageAndDevToolsConstraints)
        NSLayoutConstraint.activate(horizontalLayoutConstraints)
    }

    /// Invoked whenever the Side Panel Rail toggles mode or resizes width so rail visibility
    /// updates `primaryHostArea` inset while keeping the Side Panel cleanly synchronized.
    public func notifySidePanelLayoutDidChange() {
        if let panelView = sidePanelSlot?.containerView {
            applySidePanelOverlayShadow(to: panelView)
        }
        // Synchronize overlay-window hosting & geometry FIRST so `panelView.superview` and
        // `overlayWin.frame` already reflect the final target width before laying out `self`.
        syncSidePanelOverlayWindow()
        applyHorizontalLayoutConstraints()
        needsLayout = true
        layoutSubtreeIfNeeded()
        syncActiveTabSizeIfNeeded(force: true)
        syncSidePanelOverlayWindow()
    }

    private func unregisterOverlayParentWindowObservers() {
        let nc = NotificationCenter.default
        for token in overlayParentObservers {
            nc.removeObserver(token)
        }
        overlayParentObservers.removeAll()
        observedOverlayParentWindow = nil
    }

    private func registerOverlayParentWindowObservers(for parentWindow: NSWindow?) {
        if observedOverlayParentWindow === parentWindow {
            return
        }
        unregisterOverlayParentWindowObservers()
        guard let parentWindow else { return }
        observedOverlayParentWindow = parentWindow
        let nc = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didResizeNotification,
            NSWindow.didMoveNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.willCloseNotification,
            NSWindow.didEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification,
        ]
        for name in names {
            let isWillClose = (name == NSWindow.willCloseNotification)
            let token = nc.addObserver(forName: name, object: parentWindow, queue: .main) { [weak self] _ in
                if isWillClose {
                    MainActor.assumeIsolated {
                        self?.detachSidePanelFromOverlayWindow(reattachInline: false)
                    }
                    return
                }
                Task { @MainActor [weak self] in
                    self?.syncSidePanelOverlayWindow()
                }
            }
            overlayParentObservers.append(token)
        }
    }

    private func resolvedSidePanelWidth(for panelView: NSView) -> CGFloat {
        for constraint in panelView.constraints where constraint.firstAttribute == .width
            && constraint.secondItem == nil && constraint.isActive
        {
            return constraint.constant
        }
        return max(panelView.fittingSize.width, panelView.frame.width)
    }

    private func detachSidePanelFromOverlayWindow(reattachInline: Bool) {
        NSLayoutConstraint.deactivate(sidePanelOverlayConstraints)
        sidePanelOverlayConstraints.removeAll()
        sidePanelOverlayConstraintsPosition = nil
        if let overlayWin = sidePanelOverlayWindow {
            if let parentWin = overlayWin.parent {
                parentWin.removeChildWindow(overlayWin)
            }
            overlayWin.orderOut(nil)
        }
        if reattachInline, let panelView = sidePanelSlot?.containerView, panelView.superview !== self {
            mountSidePanelInline(panelView)
            applyHorizontalLayoutConstraints()
            needsLayout = true
            layoutSubtreeIfNeeded()
            panelView.needsDisplay = true
        }
    }

    private func installSidePanelOverlayConstraints(panelView: NSView, in overlayContent: NSView) {
        NSLayoutConstraint.deactivate(sidePanelOverlayConstraints)
        let leading = panelView.leadingAnchor.constraint(equalTo: overlayContent.leadingAnchor)
        let trailing = panelView.trailingAnchor.constraint(equalTo: overlayContent.trailingAnchor)
        // Anchor the docked edge with `.required` and the opposite edge with `.defaultHigh` so
        // resizing `panelView.totalWidthConstraint` between 44pt (`railOnly`) and 424pt (`expanded`)
        // never triggers a transient required-width conflict inside `SidePanelOverlayWindow`.
        if sidePanelPosition == .right {
            leading.priority = .defaultHigh
            trailing.priority = .required
        } else {
            leading.priority = .required
            trailing.priority = .defaultHigh
        }
        sidePanelOverlayConstraints = [
            leading,
            trailing,
            panelView.topAnchor.constraint(equalTo: overlayContent.topAnchor),
            panelView.bottomAnchor.constraint(equalTo: overlayContent.bottomAnchor),
        ]
        NSLayoutConstraint.activate(sidePanelOverlayConstraints)
        sidePanelOverlayConstraintsPosition = sidePanelPosition
    }

    /// Hosts the visible Side Panel (`44pt` rail or expanded drawer) in a borderless child `NSWindow`
    /// ordered above CEF Chrome Views child windows so toggling `>` / `<` never reparents across
    /// windows and the 44px rail buttons are never occluded or left off-position.
    private func syncSidePanelOverlayWindow() {
        guard let slot = sidePanelSlot else {
            detachSidePanelFromOverlayWindow(reattachInline: false)
            return
        }
        let panelView = slot.containerView
        let targetWidth = resolvedSidePanelWidth(for: panelView)
        let shouldFloat = (window != nil
            && window!.isVisible
            && !window!.isMiniaturized
            && !isHiddenOrHasHiddenAncestor
            && slot.isVisible
            && !panelView.isHidden
            && targetWidth > 0.5
            && bounds.width > 1.0
            && bounds.height > 1.0)

        guard shouldFloat, let parentWin = window else {
            detachSidePanelFromOverlayWindow(reattachInline: true)
            return
        }

        let overlayWin: SidePanelOverlayWindow
        if let existing = sidePanelOverlayWindow {
            overlayWin = existing
        } else {
            let created = SidePanelOverlayWindow(
                contentRect: NSRect(x: 0, y: 0, width: targetWidth, height: bounds.height)
            )
            sidePanelOverlayWindow = created
            overlayWin = created
        }

        if overlayWin.appearance !== parentWin.appearance {
            overlayWin.appearance = parentWin.appearance
        }

        let clampedWidth = min(targetWidth, max(SidePanelMetrics.railWidth, bounds.width))
        let localX: CGFloat = (sidePanelPosition == .right)
            ? (bounds.maxX - clampedWidth)
            : bounds.minX
        let localRect = NSRect(x: localX, y: bounds.minY, width: clampedWidth, height: bounds.height)
        let rectInWindow = convert(localRect, to: nil)
        let screenRect = parentWin.convertToScreen(rectInWindow)

        // Update overlay window frame BEFORE laying out `panelView` so `overlayContent.bounds`
        // matches `panelView.totalWidthConstraint` cleanly with zero transient clipping.
        let frameChanged = !NSEqualRects(overlayWin.frame, screenRect)
        if frameChanged {
            overlayWin.setFrame(screenRect, display: true)
        }

        if let overlayContent = overlayWin.contentView {
            let needsAttach = (panelView.superview !== overlayContent)
            let needsConstraintRefresh = needsAttach || (sidePanelOverlayConstraintsPosition != sidePanelPosition)
            if needsAttach {
                NSLayoutConstraint.deactivate(sidePanelVerticalConstraints)
                sidePanelVerticalConstraints.removeAll()
                panelView.removeFromSuperview()
                panelView.translatesAutoresizingMaskIntoConstraints = false
                overlayContent.addSubview(panelView)
            }
            if needsConstraintRefresh {
                installSidePanelOverlayConstraints(panelView: panelView, in: overlayContent)
            }
            if needsAttach {
                applyHorizontalLayoutConstraints()
            }
            if needsConstraintRefresh || frameChanged || panelView.needsLayout {
                overlayContent.needsLayout = true
                overlayContent.layoutSubtreeIfNeeded()
                panelView.needsDisplay = true
            }
        }

        if overlayWin.parent !== parentWin {
            overlayWin.parent?.removeChildWindow(overlayWin)
            parentWin.addChildWindow(overlayWin, ordered: .above)
        } else {
            // Re-order above any newly attached CEF Chrome child NSWindow.
            parentWin.removeChildWindow(overlayWin)
            parentWin.addChildWindow(overlayWin, ordered: .above)
        }
    }

    /// Synchronizes the active tab's live CEF child view size to `primaryHostArea.bounds.size`.
    public func syncActiveTabSizeIfNeeded(force: Bool = false) {
        guard let activeTabID,
              let handle = cefHandlesByTabID[activeTabID],
              !prism_cef_host_is_torn_down(handle)
        else {
            return
        }

        let targetSize = primaryHostArea.bounds.size
        guard targetSize.width > 0, targetSize.height > 0 else {
            return
        }

        if !force && lastResizedTabID == activeTabID && lastResizedSize == targetSize {
            return
        }

        prism_cef_host_resize_view(handle, Double(targetSize.width), Double(targetSize.height))
        resizeDispatchCount += 1
        lastResizedSize = targetSize
        lastResizedTabID = activeTabID
    }

    /// Synchronizes CEF browser focus and native AppKit First Responder to the active tab view.
    public func focusActiveTabView() {
        guard let activeTabID,
              let handle = cefHandlesByTabID[activeTabID],
              !prism_cef_host_is_torn_down(handle)
        else {
            return
        }

        prism_cef_host_focus_view(handle)
        focusDispatchCount += 1
        lastFocusedTabID = activeTabID
    }

    /// Releases Live CEF browser focus to native AppKit chrome (Omnibox, Find Bar, popovers)
    /// without deactivating Chromium's `BrowserList`, preserving extension overlay & `chrome.tabs.query` context.
    public func unfocusActiveTabView() {
        guard let activeTabID,
              let handle = cefHandlesByTabID[activeTabID],
              !prism_cef_host_is_torn_down(handle)
        else {
            return
        }

        prism_cef_host_set_focus_ex(handle, false, true)
        unfocusDispatchCount += 1
    }

    // MARK: - Native Trackpad Swipe & Esc Hardware Takeover

    public override func swipe(with event: NSEvent) {
        handleSwipe(deltaX: event.deltaX)
    }

    /// Directly testable trackpad horizontal swipe dispatcher.
    public func handleSwipe(deltaX: CGFloat) {
        if deltaX > 0 {
            onSwipeBack?()
        } else if deltaX < 0 {
            onSwipeForward?()
        }
    }

    public override func cancelOperation(_ sender: Any?) {
        onEmergencyCancelAgent?()
    }

    public override func keyDown(with event: NSEvent) {
        // Hardware Esc key (kVK_Escape == 53) must immediately trigger 100ms agent takeover.
        if event.keyCode == 53 {
            onEmergencyCancelAgent?()
            return
        }
        super.keyDown(with: event)
    }
}

/// Borderless key-capable child panel floating the expanded Side Panel drawer above
/// CEF Chrome Views child windows without reflowing the active webpage.
@MainActor
private final class SidePanelOverlayWindow: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        animationBehavior = .none
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Strictly opaque backing surface hosting per-tab CEF `NSView` instances so macOS
/// behind-window vibrancy never penetrates or washes out Chromium web rendering.
@MainActor
private final class OpaqueWebHostSurfaceView: NSView {
    override var isOpaque: Bool {
        true
    }

    override var allowsVibrancy: Bool {
        false
    }

    override var wantsUpdateLayer: Bool {
        true
    }

    override init(frame frameRect: NSRect) {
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
            ? NSColor(srgbRed: 0x20 / 255.0, green: 0x21 / 255.0, blue: 0x24 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        layer.isOpaque = true
        layer.backgroundColor = surfaceColor.cgColor
    }
}
