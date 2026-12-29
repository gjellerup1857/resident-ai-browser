import AppKit
import Foundation

// ============================================================================
// Project Prism for macOS — Embedded Chromium DevTools Dock Panel Controller
// ============================================================================
// Pure native Swift 6 + AppKit dockable DevTools container supporting:
// - Right dock (default, 320...960pt, default 480pt)
// - Bottom dock (200...560pt, default 320pt)
// - Undocked standalone native NSWindow (`isReleasedWhenClosed == false`)
// - 6pt interactive drag divider (`DevToolsSplitDividerView`)
// - 30pt compact adaptive light/dark native AppKit header bar
// - Strictly opaque `devToolsHostContainerView` (`isOpaque == true`,
//   `allowsVibrancy == false`, zero `NSVisualEffectView` ancestors) for CEF
//   `ShowDevTools` `SetAsChild` embedding.

// MARK: - Dock Mode & Initial Panel Models

/// Docking presentation modes for the embedded Chromium DevTools panel.
public enum DevToolsDockMode: String, Codable, Sendable, CaseIterable {
    /// Docked to the right side of the browser viewport (default).
    case right
    /// Docked to the bottom of the browser viewport.
    case bottom
    /// Undocked into a standalone native macOS `NSWindow`.
    case undocked
}

/// Target DevTools Frontend tab to focus when opening or jumping to DevTools.
public enum DevToolsInitialPanel: String, Codable, Sendable, CaseIterable {
    case elements
    case console
    case network
    case sources
    case performance
    case memory
}

/// Canonical layout metrics and clamping helpers for the embedded DevTools panel.
public enum DevToolsPanelMetrics: Sendable {
    /// Interactive drag splitter thickness (`6pt`).
    public static let dividerThickness: CGFloat = 6
    /// Compact native AppKit control header height (`30pt`).
    public static let headerHeight: CGFloat = 30

    /// Right-docked width bounds (`320...960pt`, default `480pt`).
    public static let minRightWidth: CGFloat = 320
    public static let maxRightWidth: CGFloat = 960
    public static let defaultRightWidth: CGFloat = 480

    /// Bottom-docked height bounds (`200...560pt`, default `320pt`).
    public static let minBottomHeight: CGFloat = 200
    public static let maxBottomHeight: CGFloat = 560
    public static let defaultBottomHeight: CGFloat = 320

    /// Standalone undocked window size defaults.
    public static let defaultUndockedSize = CGSize(width: 960, height: 680)
    public static let minUndockedSize = CGSize(width: 480, height: 320)

    /// Clamps a requested right-docked width strictly within `320...960pt`.
    public static func clampedRightWidth(_ width: CGFloat) -> CGFloat {
        guard width.isFinite else { return defaultRightWidth }
        return min(max(width, minRightWidth), maxRightWidth)
    }

    /// Clamps a requested bottom-docked height strictly within `200...560pt`.
    public static func clampedBottomHeight(_ height: CGFloat) -> CGFloat {
        guard height.isFinite else { return defaultBottomHeight }
        return min(max(height, minBottomHeight), maxBottomHeight)
    }
}

// MARK: - Decoupled CEF Host Bridge

/// Decoupled closure bridge allowing `BrowserWindowController` to wire real
/// `CefBridge` (`prism_cef_host_open_embedded_devtools` / resize / close) while
/// keeping `DevToolsPanelController` 100% unit-testable without live CEF.
public struct DevToolsHostBridge: Sendable {
    public typealias OpenHandler = @MainActor @Sendable (
        _ containerView: NSView,
        _ rect: CGRect,
        _ inspectPoint: CGPoint?
    ) -> Bool
    public typealias ResizeHandler = @MainActor @Sendable (_ size: CGSize) -> Void
    public typealias CloseHandler = @MainActor @Sendable () -> Void
    public typealias FocusPanelHandler = @MainActor @Sendable (_ panel: DevToolsInitialPanel) -> Void

    public var openEmbeddedDevTools: OpenHandler
    public var resizeEmbeddedDevTools: ResizeHandler
    public var closeEmbeddedDevTools: CloseHandler
    public var focusPanel: FocusPanelHandler

    public init(
        openEmbeddedDevTools: @escaping OpenHandler,
        resizeEmbeddedDevTools: @escaping ResizeHandler,
        closeEmbeddedDevTools: @escaping CloseHandler,
        focusPanel: @escaping FocusPanelHandler = { _ in }
    ) {
        self.openEmbeddedDevTools = openEmbeddedDevTools
        self.resizeEmbeddedDevTools = resizeEmbeddedDevTools
        self.closeEmbeddedDevTools = closeEmbeddedDevTools
        self.focusPanel = focusPanel
    }

    /// Safe default no-op bridge returning `true` for open.
    public static let noop = DevToolsHostBridge(
        openEmbeddedDevTools: { _, _, _ in true },
        resizeEmbeddedDevTools: { _ in },
        closeEmbeddedDevTools: {},
        focusPanel: { _ in }
    )
}

// MARK: - 6pt Interactive Split Divider View

/// Interactive `6pt` drag divider separating the webpage viewport from the docked DevTools panel.
/// Supports vertical splitting (`.right` dock, horizontal resize cursor) and horizontal splitting
/// (`.bottom` dock, vertical resize cursor) with zero `NSVisualEffectView`.
@MainActor
public final class DevToolsSplitDividerView: NSView {
    public enum Orientation: Sendable {
        /// Vertical bar along the left edge of a right-docked DevTools panel.
        case vertical
        /// Horizontal bar along the top edge of a bottom-docked DevTools panel.
        case horizontal
    }

    public var orientation: Orientation = .vertical {
        didSet {
            guard oldValue != orientation else { return }
            window?.invalidateCursorRects(for: self)
            needsDisplay = true
        }
    }

    /// Invoked once when the user presses down to start dragging.
    public var onDragBegan: (() -> Void)?
    /// Invoked continuously during drag with signed delta in screen points (`dx` for `.vertical`, `dy` for `.horizontal`).
    public var onDragDelta: ((CGFloat) -> Void)?
    /// Invoked when the drag gesture ends.
    public var onDragEnded: (() -> Void)?

    private var dragOriginScreenPoint: CGPoint?
    private var isHovered: Bool = false
    private var isDragging: Bool = false
    private var hoverTrackingArea: NSTrackingArea?

    public override var isOpaque: Bool {
        true
    }

    public override var allowsVibrancy: Bool {
        false
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.isOpaque = true
        setAccessibilityIdentifier("prism.devtools.splitDivider")
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    public override func resetCursorRects() {
        let cursor: NSCursor = (orientation == .vertical) ? .resizeLeftRight : .resizeUpDown
        addCursorRect(bounds, cursor: cursor)
    }

    public override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    public override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    public override func mouseDown(with event: NSEvent) {
        dragOriginScreenPoint = NSEvent.mouseLocation
        isDragging = true
        needsDisplay = true
        onDragBegan?()
    }

    public override func mouseDragged(with event: NSEvent) {
        guard let origin = dragOriginScreenPoint else { return }
        let current = NSEvent.mouseLocation
        let delta: CGFloat = (orientation == .vertical)
            ? (current.x - origin.x)
            : (current.y - origin.y)
        onDragDelta?(delta)
    }

    public override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        dragOriginScreenPoint = nil
        isDragging = false
        needsDisplay = true
        onDragEnded?()
    }

    /// Programmatic drag helper enabling deterministic unit testing without synthetic `NSEvent` injection.
    public func simulateDrag(delta: CGFloat) {
        onDragBegan?()
        onDragDelta?(delta)
        onDragEnded?()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    public override func draw(_ dirtyRect: NSRect) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

        // Solid opaque background matching the DevTools chrome surface.
        let backgroundColor: NSColor = isDark
            ? NSColor(srgbRed: 0x20 / 255.0, green: 0x21 / 255.0, blue: 0x24 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0xF1 / 255.0, green: 0xF3 / 255.0, blue: 0xF4 / 255.0, alpha: 1.0)
        backgroundColor.setFill()
        dirtyRect.fill()

        // 1pt hairline border along the leading (vertical) or top (horizontal) edge.
        let hairlineColor: NSColor
        if isDragging || isHovered {
            hairlineColor = NSColor.controlAccentColor.withAlphaComponent(isDragging ? 0.85 : 0.55)
        } else if isDark {
            hairlineColor = NSColor(srgbRed: 0x3C / 255.0, green: 0x40 / 255.0, blue: 0x43 / 255.0, alpha: 1.0)
        } else {
            hairlineColor = NSColor(srgbRed: 0xDA / 255.0, green: 0xDC / 255.0, blue: 0xE0 / 255.0, alpha: 1.0)
        }
        hairlineColor.setFill()

        switch orientation {
        case .vertical:
            NSRect(x: 0, y: 0, width: 1, height: bounds.height).fill()
            // Subtle center grip pill
            let gripHeight: CGFloat = min(28, max(0, bounds.height - 16))
            if gripHeight > 4 {
                let gripRect = NSRect(
                    x: (bounds.width - 2) * 0.5,
                    y: (bounds.height - gripHeight) * 0.5,
                    width: 2,
                    height: gripHeight
                )
                let gripColor = (isDragging || isHovered)
                    ? NSColor.controlAccentColor.withAlphaComponent(0.75)
                    : NSColor.tertiaryLabelColor.withAlphaComponent(0.45)
                gripColor.setFill()
                NSBezierPath(roundedRect: gripRect, xRadius: 1, yRadius: 1).fill()
            }
        case .horizontal:
            NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
            let gripWidth: CGFloat = min(28, max(0, bounds.width - 16))
            if gripWidth > 4 {
                let gripRect = NSRect(
                    x: (bounds.width - gripWidth) * 0.5,
                    y: (bounds.height - 2) * 0.5,
                    width: gripWidth,
                    height: 2
                )
                let gripColor = (isDragging || isHovered)
                    ? NSColor.controlAccentColor.withAlphaComponent(0.75)
                    : NSColor.tertiaryLabelColor.withAlphaComponent(0.45)
                gripColor.setFill()
                NSBezierPath(roundedRect: gripRect, xRadius: 1, yRadius: 1).fill()
            }
        }
    }
}

// MARK: - Non-Isolated Zero-Leak Cleanup Box

/// Non-isolated teardown box ensuring `DevToolsPanelController.deinit` safely releases
/// the undocked `NSWindow` and invokes `closeEmbeddedDevTools()` with zero leaks under Swift 6.
private final class DevToolsLifecycleCleanupBox: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen: Bool = false
    private var closeHandler: DevToolsHostBridge.CloseHandler?
    private var undockedWindow: NSWindow?

    func update(
        isOpen: Bool,
        closeHandler: DevToolsHostBridge.CloseHandler?,
        undockedWindow: NSWindow?
    ) {
        lock.lock()
        self.isOpen = isOpen
        self.closeHandler = closeHandler
        self.undockedWindow = undockedWindow
        lock.unlock()
    }

    func cleanupOnDealloc() {
        lock.lock()
        let shouldClose = isOpen
        let handler = closeHandler
        let window = undockedWindow
        isOpen = false
        closeHandler = nil
        undockedWindow = nil
        lock.unlock()

        guard shouldClose || window != nil else { return }

        let performTeardown: @MainActor () -> Void = {
            if let window {
                window.delegate = nil
                window.makeFirstResponder(nil)
                window.orderOut(nil)
                window.contentView = nil
                window.close()
            }
            if shouldClose {
                handler?()
            }
        }

        if Thread.isMainThread {
            MainActor.assumeIsolated {
                performTeardown()
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    performTeardown()
                }
            }
        }
    }
}

// MARK: - Undocked Window Delegate Relay

@MainActor
private final class DevToolsUndockedWindowDelegate: NSObject, NSWindowDelegate {
    weak var controller: DevToolsPanelController?

    init(controller: DevToolsPanelController) {
        self.controller = controller
    }

    func windowDidResize(_ notification: Notification) {
        controller?.handleUndockedWindowDidResize()
    }

    func windowWillClose(_ notification: Notification) {
        controller?.handleUndockedWindowWillClose()
    }
}

// MARK: - DevTools Panel Controller

/// Pure native AppKit controller hosting embedded Chromium DevTools Frontend (`SetAsChild`)
/// in `.right`, `.bottom`, or `.undocked` (`NSWindow`) layouts with zero `NSVisualEffectView`.
@MainActor
public final class DevToolsPanelController {
    // MARK: - Public Views

    /// Root docked container view attached inside the browser window split layout.
    /// Hidden with `0pt` docked thickness when closed or `.undocked`.
    public let containerView: NSView

    /// Interactive `6pt` drag divider positioned along the leading edge (`.right`) or top edge (`.bottom`).
    public let dividerView: DevToolsSplitDividerView

    /// Strictly opaque container (`isOpaque == true`, `allowsVibrancy == false`) passed directly to
    /// CEF `ShowDevTools` (`SetAsChild`) to host Chromium's full DevTools Frontend.
    public let devToolsHostContainerView: NSView

    /// Compact `30pt` adaptive light/dark native AppKit control bar.
    public let headerBarView: NSView

    /// Inspectable header controls.
    public let titleLabel: NSTextField
    public let deviceToolbarButton: NSButton
    public let dockRightButton: NSButton
    public let dockBottomButton: NSButton
    public let undockButton: NSButton
    public let closeButton: NSButton

    // MARK: - Public State & Callbacks

    /// Decoupled CEF bridge closures (injectable for live `CefBridge` or mock unit tests).
    public var hostBridge: DevToolsHostBridge {
        didSet {
            syncCleanupBox()
        }
    }

    /// Whether the DevTools panel is currently open.
    public private(set) var isOpen: Bool = false

    /// Current docking presentation mode (`.right` default).
    public private(set) var dockMode: DevToolsDockMode

    /// Right-docked panel width in points (`320...960pt`, default `480pt`).
    public private(set) var dockedRightWidth: CGFloat

    /// Bottom-docked panel height in points (`200...560pt`, default `320pt`).
    public private(set) var dockedBottomHeight: CGFloat

    /// Whether the responsive mobile device toolbar (`⌘⇧M`) toggle button is active.
    public private(set) var isDeviceToolbarActive: Bool = false

    /// Most recent panel tab requested via `open` or `focusPanel`.
    public private(set) var lastInitialPanel: DevToolsInitialPanel?

    /// Most recent viewport coordinate passed via right-click "Inspect" (`inspectPoint`).
    public private(set) var lastInspectPoint: CGPoint?

    /// Standalone native window created while open in `.undocked` mode (`isReleasedWhenClosed == false`).
    public private(set) var undockedWindow: NSWindow?

    /// Effective thickness reserved in the parent browser window (`0` when closed or `.undocked`).
    public var preferredDockedThickness: CGFloat {
        guard isOpen else { return 0 }
        switch dockMode {
        case .right:
            return dockedRightWidth
        case .bottom:
            return dockedBottomHeight
        case .undocked:
            return 0
        }
    }

    /// Invoked whenever docked open/close, dock mode, or dragged width/height changes layout geometry.
    public var onLayoutDidChange: (() -> Void)?

    /// Invoked when the user toggles the mobile device emulation toolbar (`⌘⇧M`) button.
    public var onDeviceToolbarToggled: ((Bool) -> Void)?

    /// Invoked whenever `dockMode` transitions between `.right`, `.bottom`, and `.undocked`.
    public var onDockModeChanged: ((DevToolsDockMode) -> Void)?

    /// Invoked whenever DevTools opens (`true`) or closes (`false`).
    public var onOpenStateChanged: ((Bool) -> Void)?

    // MARK: - Private Hierarchy & Constraints

    private let rootSurfaceView: DevToolsRootContainerView
    private let panelContentView: OpaqueDevToolsSurfaceView
    private let headerBottomBorder: OpaqueDevToolsBorderView
    private let hostSurfaceView: OpaqueDevToolsHostView

    private var dockedLayoutConstraints: [NSLayoutConstraint] = []
    private var dockedSizeConstraint: NSLayoutConstraint?
    private var undockedContentConstraints: [NSLayoutConstraint] = []

    private var dragStartThickness: CGFloat = DevToolsPanelMetrics.defaultRightWidth
    private var lastReportedHostSize: CGSize = .zero
    private var isClosingUndockedWindowProgrammatically: Bool = false
    private var undockedWindowDelegate: DevToolsUndockedWindowDelegate?
    private let cleanupBox = DevToolsLifecycleCleanupBox()

    // MARK: - Initialization & Deinit

    public init(
        hostBridge: DevToolsHostBridge = .noop,
        initialDockMode: DevToolsDockMode = .right,
        initialRightWidth: CGFloat = DevToolsPanelMetrics.defaultRightWidth,
        initialBottomHeight: CGFloat = DevToolsPanelMetrics.defaultBottomHeight
    ) {
        self.hostBridge = hostBridge
        self.dockMode = initialDockMode
        self.dockedRightWidth = DevToolsPanelMetrics.clampedRightWidth(initialRightWidth)
        self.dockedBottomHeight = DevToolsPanelMetrics.clampedBottomHeight(initialBottomHeight)

        let rootView = DevToolsRootContainerView()
        self.rootSurfaceView = rootView
        self.containerView = rootView

        self.dividerView = DevToolsSplitDividerView()
        self.panelContentView = OpaqueDevToolsSurfaceView(role: .hostBackground)
        self.headerBarView = OpaqueDevToolsSurfaceView(role: .headerBar)
        self.headerBottomBorder = OpaqueDevToolsBorderView()

        let hostView = OpaqueDevToolsHostView()
        self.hostSurfaceView = hostView
        self.devToolsHostContainerView = hostView

        self.titleLabel = NSTextField(labelWithString: "開發人員工具")
        self.deviceToolbarButton = NSButton()
        self.dockRightButton = NSButton()
        self.dockBottomButton = NSButton()
        self.undockButton = NSButton()
        self.closeButton = NSButton()

        setupViewHierarchy()
        setupHeaderControls()
        setupDividerCallbacks()
        setupHostResizeCallback()
        applyClosedDockedState()
        updateHeaderControlStates()
        syncCleanupBox()
    }

    deinit {
        cleanupBox.cleanupOnDealloc()
    }

    // MARK: - Public Lifecycle API

    /// Opens the embedded DevTools panel (or updates inspect target / focused tab when already open).
    /// Returns `true` if the CEF host bridge succeeded in opening or focusing DevTools.
    @discardableResult
    public func open(
        inspectPoint: CGPoint? = nil,
        initialPanel: DevToolsInitialPanel? = nil
    ) -> Bool {
        let wasOpen = isOpen
        let previousInspectPoint = lastInspectPoint
        let previousInitialPanel = lastInitialPanel

        isOpen = true
        lastInspectPoint = inspectPoint
        if let initialPanel {
            lastInitialPanel = initialPanel
        }

        if !wasOpen {
            mountForCurrentDockMode()
        } else if dockMode == .undocked {
            undockedWindow?.makeKeyAndOrderFront(nil)
        }

        let targetRect = resolvedHostContainerRect()
        let opened = hostBridge.openEmbeddedDevTools(
            devToolsHostContainerView,
            targetRect,
            inspectPoint
        )

        guard opened else {
            if !wasOpen {
                isOpen = false
                lastInspectPoint = previousInspectPoint
                lastInitialPanel = previousInitialPanel
                teardownUndockedWindowIfNeeded(reattachContentToContainer: true)
                applyClosedDockedState()
                syncCleanupBox()
            }
            return false
        }

        lastReportedHostSize = targetRect.size

        if let initialPanel {
            hostBridge.focusPanel(initialPanel)
        }

        syncCleanupBox()
        updateHeaderControlStates()

        if !wasOpen {
            onOpenStateChanged?(true)
            onLayoutDidChange?()
        }

        return true
    }

    /// Toggles the DevTools panel open or closed.
    public func toggle(initialPanel: DevToolsInitialPanel? = nil) {
        if isOpen {
            close()
        } else {
            _ = open(inspectPoint: nil, initialPanel: initialPanel)
        }
    }

    /// Closes the embedded DevTools panel, releases any undocked `NSWindow`, and invokes
    /// `hostBridge.closeEmbeddedDevTools()` with zero leaks.
    public func close() {
        guard isOpen || undockedWindow != nil else { return }

        let wasOpen = isOpen
        isOpen = false
        lastInspectPoint = nil
        lastReportedHostSize = .zero

        if isDeviceToolbarActive {
            setDeviceToolbarActive(false)
        }

        teardownUndockedWindowIfNeeded(reattachContentToContainer: true)
        applyClosedDockedState()

        if wasOpen {
            hostBridge.closeEmbeddedDevTools()
        }

        syncCleanupBox()
        updateHeaderControlStates()

        if wasOpen {
            onOpenStateChanged?(false)
            onLayoutDidChange?()
        }
    }

    /// Switches between `.right`, `.bottom`, and `.undocked` presentation modes.
    public func setDockMode(_ mode: DevToolsDockMode) {
        guard dockMode != mode else { return }
        dockMode = mode
        updateHeaderControlStates()

        if isOpen {
            mountForCurrentDockMode()
            onDockModeChanged?(mode)
            onLayoutDidChange?()
            handleHostResize()
        } else {
            applyClosedDockedState()
            onDockModeChanged?(mode)
        }

        syncCleanupBox()
    }

    /// Synchronizes the embedded CEF DevTools view dimensions to `devToolsHostContainerView`.
    public func handleHostResize() {
        guard isOpen else { return }
        let targetSize = resolvedHostContainerRect().size
        guard targetSize.width > 0, targetSize.height > 0 else { return }
        lastReportedHostSize = targetSize
        hostBridge.resizeEmbeddedDevTools(targetSize)
    }

    /// Updates the mobile device emulation toolbar (`⌘⇧M`) active toggle state and highlights the header button.
    public func setDeviceToolbarActive(_ active: Bool) {
        guard isDeviceToolbarActive != active else { return }
        isDeviceToolbarActive = active
        updateDeviceToolbarButtonAppearance()
        onDeviceToolbarToggled?(active)
    }

    /// Updates the right-docked panel width, strictly clamped to `320...960pt`.
    public func setDockedRightWidth(_ width: CGFloat) {
        let clamped = DevToolsPanelMetrics.clampedRightWidth(width)
        guard dockedRightWidth != clamped else { return }
        dockedRightWidth = clamped

        if isOpen && dockMode == .right {
            dockedSizeConstraint?.constant = clamped
            containerView.needsLayout = true
            containerView.layoutSubtreeIfNeeded()
            onLayoutDidChange?()
            handleHostResize()
        }
    }

    /// Updates the bottom-docked panel height, strictly clamped to `200...560pt`.
    public func setDockedBottomHeight(_ height: CGFloat) {
        let clamped = DevToolsPanelMetrics.clampedBottomHeight(height)
        guard dockedBottomHeight != clamped else { return }
        dockedBottomHeight = clamped

        if isOpen && dockMode == .bottom {
            dockedSizeConstraint?.constant = clamped
            containerView.needsLayout = true
            containerView.layoutSubtreeIfNeeded()
            onLayoutDidChange?()
            handleHostResize()
        }
    }

    // MARK: - Undocked Window Delegate Handlers

    fileprivate func handleUndockedWindowDidResize() {
        guard isOpen, dockMode == .undocked else { return }
        handleHostResize()
    }

    fileprivate func handleUndockedWindowWillClose() {
        guard !isClosingUndockedWindowProgrammatically else { return }
        close()
    }

    // MARK: - View Hierarchy Setup (Zero NSVisualEffectView, Non-Expanding AutoLayout)

    private func setupViewHierarchy() {
        rootSurfaceView.translatesAutoresizingMaskIntoConstraints = false
        rootSurfaceView.setContentHuggingPriority(.init(1), for: .horizontal)
        rootSurfaceView.setContentHuggingPriority(.init(1), for: .vertical)
        rootSurfaceView.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        rootSurfaceView.setContentCompressionResistancePriority(.init(1), for: .vertical)
        rootSurfaceView.setAccessibilityIdentifier("prism.devtools.container")

        panelContentView.translatesAutoresizingMaskIntoConstraints = false
        panelContentView.setContentHuggingPriority(.init(1), for: .horizontal)
        panelContentView.setContentHuggingPriority(.init(1), for: .vertical)
        panelContentView.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        panelContentView.setContentCompressionResistancePriority(.init(1), for: .vertical)
        panelContentView.setAccessibilityIdentifier("prism.devtools.panelContent")

        headerBarView.translatesAutoresizingMaskIntoConstraints = false
        headerBarView.setAccessibilityIdentifier("prism.devtools.headerBar")

        headerBottomBorder.translatesAutoresizingMaskIntoConstraints = false

        hostSurfaceView.translatesAutoresizingMaskIntoConstraints = false
        hostSurfaceView.setContentHuggingPriority(.init(1), for: .horizontal)
        hostSurfaceView.setContentHuggingPriority(.init(1), for: .vertical)
        hostSurfaceView.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        hostSurfaceView.setContentCompressionResistancePriority(.init(1), for: .vertical)
        hostSurfaceView.setAccessibilityIdentifier("prism.devtools.hostContainer")

        panelContentView.addSubview(headerBarView)
        panelContentView.addSubview(headerBottomBorder)
        panelContentView.addSubview(hostSurfaceView)

        let headerHeightConstraint = headerBarView.heightAnchor.constraint(
            equalToConstant: DevToolsPanelMetrics.headerHeight
        )
        headerHeightConstraint.priority = .defaultHigh

        let borderHeightConstraint = headerBottomBorder.heightAnchor.constraint(equalToConstant: 1)
        borderHeightConstraint.priority = .defaultHigh

        NSLayoutConstraint.activate([
            headerBarView.topAnchor.constraint(equalTo: panelContentView.topAnchor),
            headerBarView.leadingAnchor.constraint(equalTo: panelContentView.leadingAnchor),
            headerBarView.trailingAnchor.constraint(equalTo: panelContentView.trailingAnchor),
            headerHeightConstraint,

            headerBottomBorder.topAnchor.constraint(equalTo: headerBarView.bottomAnchor),
            headerBottomBorder.leadingAnchor.constraint(equalTo: panelContentView.leadingAnchor),
            headerBottomBorder.trailingAnchor.constraint(equalTo: panelContentView.trailingAnchor),
            borderHeightConstraint,

            hostSurfaceView.topAnchor.constraint(equalTo: headerBottomBorder.bottomAnchor),
            hostSurfaceView.leadingAnchor.constraint(equalTo: panelContentView.leadingAnchor),
            hostSurfaceView.trailingAnchor.constraint(equalTo: panelContentView.trailingAnchor),
            hostSurfaceView.bottomAnchor.constraint(equalTo: panelContentView.bottomAnchor),
        ])

        rootSurfaceView.addSubview(dividerView)
        rootSurfaceView.addSubview(panelContentView)
    }

    private func setupHeaderControls() {
        // Left cluster: Device toolbar toggle (`⌘⇧M`) + Title label
        configureHeaderIconButton(
            deviceToolbarButton,
            symbolName: "ipad.and.iphone",
            fallbackTitle: "M",
            toolTip: "行動裝置工具列 (⌘⇧M)",
            accessibilityID: "prism.devtools.deviceToolbarButton",
            action: #selector(handleDeviceToolbarButtonClicked)
        )

        titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setAccessibilityIdentifier("prism.devtools.titleLabel")

        // Right cluster: 3-way dock mode toggles + Close (`×`)
        configureHeaderIconButton(
            dockRightButton,
            symbolName: "rectangle.righthalf.inset.filled",
            fallbackTitle: "R",
            toolTip: "停靠於右側",
            accessibilityID: "prism.devtools.dockRightButton",
            action: #selector(handleDockRightClicked)
        )

        configureHeaderIconButton(
            dockBottomButton,
            symbolName: "rectangle.bottomhalf.inset.filled",
            fallbackTitle: "B",
            toolTip: "停靠於底部",
            accessibilityID: "prism.devtools.dockBottomButton",
            action: #selector(handleDockBottomClicked)
        )

        configureHeaderIconButton(
            undockButton,
            symbolName: "macwindow.on.rectangle",
            fallbackTitle: "U",
            toolTip: "取消停靠至獨立視窗",
            accessibilityID: "prism.devtools.undockButton",
            action: #selector(handleUndockClicked)
        )

        configureHeaderIconButton(
            closeButton,
            symbolName: "xmark",
            fallbackTitle: "×",
            toolTip: "關閉開發人員工具",
            accessibilityID: "prism.devtools.closeButton",
            action: #selector(handleCloseClicked)
        )

        let leftStack = NSStackView(views: [deviceToolbarButton, titleLabel])
        leftStack.orientation = .horizontal
        leftStack.alignment = .centerY
        leftStack.spacing = 6
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        let dockGroupStack = NSStackView(views: [dockRightButton, dockBottomButton, undockButton])
        dockGroupStack.orientation = .horizontal
        dockGroupStack.alignment = .centerY
        dockGroupStack.spacing = 2
        dockGroupStack.translatesAutoresizingMaskIntoConstraints = false

        let separatorView = OpaqueDevToolsBorderView()
        separatorView.translatesAutoresizingMaskIntoConstraints = false

        let rightStack = NSStackView(views: [dockGroupStack, separatorView, closeButton])
        rightStack.orientation = .horizontal
        rightStack.alignment = .centerY
        rightStack.spacing = 4
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        headerBarView.addSubview(leftStack)
        headerBarView.addSubview(rightStack)

        let leadingConstraint = leftStack.leadingAnchor.constraint(
            equalTo: headerBarView.leadingAnchor,
            constant: 8
        )
        leadingConstraint.priority = .defaultHigh

        let trailingConstraint = rightStack.trailingAnchor.constraint(
            equalTo: headerBarView.trailingAnchor,
            constant: -6
        )
        trailingConstraint.priority = .defaultHigh

        let spacingConstraint = leftStack.trailingAnchor.constraint(
            lessThanOrEqualTo: rightStack.leadingAnchor,
            constant: -8
        )
        spacingConstraint.priority = .defaultHigh

        let separatorHeight = separatorView.heightAnchor.constraint(equalToConstant: 14)
        separatorHeight.priority = .defaultHigh
        let separatorWidth = separatorView.widthAnchor.constraint(equalToConstant: 1)
        separatorWidth.priority = .defaultHigh

        NSLayoutConstraint.activate([
            leadingConstraint,
            leftStack.centerYAnchor.constraint(equalTo: headerBarView.centerYAnchor),

            trailingConstraint,
            rightStack.centerYAnchor.constraint(equalTo: headerBarView.centerYAnchor),

            spacingConstraint,
            separatorWidth,
            separatorHeight,
        ])
    }

    private func configureHeaderIconButton(
        _ button: NSButton,
        symbolName: String,
        fallbackTitle: String,
        toolTip: String,
        accessibilityID: String,
        action: Selector
    ) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.setButtonType(.momentaryChange)
        button.imagePosition = .imageOnly
        button.wantsLayer = true
        button.layer?.cornerRadius = 4
        button.toolTip = toolTip
        button.target = self
        button.action = action
        button.setAccessibilityRole(.button)
        button.setAccessibilityIdentifier(accessibilityID)
        button.setAccessibilityTitle(toolTip)
        button.setAccessibilityLabel(toolTip)

        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: toolTip) {
            let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            button.image = image.withSymbolConfiguration(config) ?? image
            button.title = ""
        } else {
            button.image = nil
            button.title = fallbackTitle
            button.imagePosition = .noImage
            button.font = .systemFont(ofSize: 11, weight: .medium)
        }

        let widthConstraint = button.widthAnchor.constraint(equalToConstant: 24)
        widthConstraint.priority = .defaultHigh
        let heightConstraint = button.heightAnchor.constraint(equalToConstant: 22)
        heightConstraint.priority = .defaultHigh
        NSLayoutConstraint.activate([widthConstraint, heightConstraint])
    }

    private func setupDividerCallbacks() {
        dividerView.onDragBegan = { [weak self] in
            guard let self else { return }
            switch self.dockMode {
            case .right:
                self.dragStartThickness = self.dockedRightWidth
            case .bottom:
                self.dragStartThickness = self.dockedBottomHeight
            case .undocked:
                break
            }
        }

        dividerView.onDragDelta = { [weak self] delta in
            guard let self, self.isOpen else { return }
            switch self.dockMode {
            case .right:
                // Leftward drag (negative deltaX) widens the right-docked DevTools panel.
                self.setDockedRightWidth(self.dragStartThickness - delta)
            case .bottom:
                // Upward drag (positive deltaY in AppKit screen coordinates) raises the bottom-docked panel.
                self.setDockedBottomHeight(self.dragStartThickness + delta)
            case .undocked:
                break
            }
        }

        dividerView.onDragEnded = { [weak self] in
            self?.handleHostResize()
        }
    }

    private func setupHostResizeCallback() {
        hostSurfaceView.onBoundsDidChange = { [weak self] newSize in
            guard let self, self.isOpen else { return }
            guard newSize.width > 0, newSize.height > 0 else { return }
            guard newSize != self.lastReportedHostSize else { return }
            self.lastReportedHostSize = newSize
            self.hostBridge.resizeEmbeddedDevTools(newSize)
        }
    }

    // MARK: - Docking Layout Management

    private func mountForCurrentDockMode() {
        switch dockMode {
        case .right:
            teardownUndockedWindowIfNeeded(reattachContentToContainer: true)
            applyInlineDockedLayout(mode: .right)
        case .bottom:
            teardownUndockedWindowIfNeeded(reattachContentToContainer: true)
            applyInlineDockedLayout(mode: .bottom)
        case .undocked:
            applyUndockedLayout()
        }
    }

    private func applyClosedDockedState() {
        NSLayoutConstraint.deactivate(dockedLayoutConstraints)
        dockedLayoutConstraints.removeAll()
        dockedSizeConstraint?.isActive = false
        dockedSizeConstraint = nil

        ensurePanelContentAttachedToRootContainer()
        dividerView.isHidden = true
        panelContentView.isHidden = true
        rootSurfaceView.isHidden = true

        // Collapse strictly to 0pt along the active dock axis so parent splits reclaim 100% space.
        let collapsedConstraint: NSLayoutConstraint
        switch dockMode {
        case .right, .undocked:
            collapsedConstraint = rootSurfaceView.widthAnchor.constraint(equalToConstant: 0)
        case .bottom:
            collapsedConstraint = rootSurfaceView.heightAnchor.constraint(equalToConstant: 0)
        }
        collapsedConstraint.priority = .defaultHigh
        collapsedConstraint.isActive = true
        dockedSizeConstraint = collapsedConstraint
    }

    private func applyInlineDockedLayout(mode: DevToolsDockMode) {
        NSLayoutConstraint.deactivate(dockedLayoutConstraints)
        dockedLayoutConstraints.removeAll()
        dockedSizeConstraint?.isActive = false
        dockedSizeConstraint = nil

        ensurePanelContentAttachedToRootContainer()

        rootSurfaceView.isHidden = false
        dividerView.isHidden = false
        panelContentView.isHidden = false

        let dividerThickness = DevToolsPanelMetrics.dividerThickness

        switch mode {
        case .right:
            dividerView.orientation = .vertical
            let dividerWidth = dividerView.widthAnchor.constraint(equalToConstant: dividerThickness)
            dividerWidth.priority = .defaultHigh

            let totalWidth = rootSurfaceView.widthAnchor.constraint(equalToConstant: dockedRightWidth)
            totalWidth.priority = .defaultHigh
            dockedSizeConstraint = totalWidth

            dockedLayoutConstraints = [
                totalWidth,
                dividerView.leadingAnchor.constraint(equalTo: rootSurfaceView.leadingAnchor),
                dividerView.topAnchor.constraint(equalTo: rootSurfaceView.topAnchor),
                dividerView.bottomAnchor.constraint(equalTo: rootSurfaceView.bottomAnchor),
                dividerWidth,

                panelContentView.leadingAnchor.constraint(equalTo: dividerView.trailingAnchor),
                panelContentView.trailingAnchor.constraint(equalTo: rootSurfaceView.trailingAnchor),
                panelContentView.topAnchor.constraint(equalTo: rootSurfaceView.topAnchor),
                panelContentView.bottomAnchor.constraint(equalTo: rootSurfaceView.bottomAnchor),
            ]

        case .bottom:
            dividerView.orientation = .horizontal
            let dividerHeight = dividerView.heightAnchor.constraint(equalToConstant: dividerThickness)
            dividerHeight.priority = .defaultHigh

            let totalHeight = rootSurfaceView.heightAnchor.constraint(equalToConstant: dockedBottomHeight)
            totalHeight.priority = .defaultHigh
            dockedSizeConstraint = totalHeight

            dockedLayoutConstraints = [
                totalHeight,
                dividerView.topAnchor.constraint(equalTo: rootSurfaceView.topAnchor),
                dividerView.leadingAnchor.constraint(equalTo: rootSurfaceView.leadingAnchor),
                dividerView.trailingAnchor.constraint(equalTo: rootSurfaceView.trailingAnchor),
                dividerHeight,

                panelContentView.topAnchor.constraint(equalTo: dividerView.bottomAnchor),
                panelContentView.leadingAnchor.constraint(equalTo: rootSurfaceView.leadingAnchor),
                panelContentView.trailingAnchor.constraint(equalTo: rootSurfaceView.trailingAnchor),
                panelContentView.bottomAnchor.constraint(equalTo: rootSurfaceView.bottomAnchor),
            ]

        case .undocked:
            return
        }

        NSLayoutConstraint.activate(dockedLayoutConstraints)
        rootSurfaceView.needsLayout = true
        rootSurfaceView.layoutSubtreeIfNeeded()
    }

    private func applyUndockedLayout() {
        // Collapse inline docked container to 0pt while keeping panelContentView in the standalone NSWindow.
        NSLayoutConstraint.deactivate(dockedLayoutConstraints)
        dockedLayoutConstraints.removeAll()
        dockedSizeConstraint?.isActive = false
        dockedSizeConstraint = nil

        dividerView.isHidden = true
        rootSurfaceView.isHidden = true

        let collapsedWidth = rootSurfaceView.widthAnchor.constraint(equalToConstant: 0)
        collapsedWidth.priority = .defaultHigh
        collapsedWidth.isActive = true
        dockedSizeConstraint = collapsedWidth

        let window = createOrReuseUndockedWindow()
        guard let windowContentView = window.contentView else { return }

        NSLayoutConstraint.deactivate(undockedContentConstraints)
        undockedContentConstraints.removeAll()

        if panelContentView.superview !== windowContentView {
            panelContentView.removeFromSuperview()
            panelContentView.translatesAutoresizingMaskIntoConstraints = false
            windowContentView.addSubview(panelContentView)
        }
        panelContentView.isHidden = false

        undockedContentConstraints = [
            panelContentView.topAnchor.constraint(equalTo: windowContentView.topAnchor),
            panelContentView.leadingAnchor.constraint(equalTo: windowContentView.leadingAnchor),
            panelContentView.trailingAnchor.constraint(equalTo: windowContentView.trailingAnchor),
            panelContentView.bottomAnchor.constraint(equalTo: windowContentView.bottomAnchor),
        ]
        NSLayoutConstraint.activate(undockedContentConstraints)

        windowContentView.needsLayout = true
        windowContentView.layoutSubtreeIfNeeded()
        window.orderFront(nil)
    }

    private func createOrReuseUndockedWindow() -> NSWindow {
        if let existing = undockedWindow {
            return existing
        }

        let initialRect = NSRect(
            origin: .zero,
            size: DevToolsPanelMetrics.defaultUndockedSize
        )
        let window = NSWindow(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "開發人員工具"
        window.identifier = NSUserInterfaceItemIdentifier("com.projectprism.devtools.undocked-window")
        window.isReleasedWhenClosed = false
        window.minSize = DevToolsPanelMetrics.minUndockedSize
        window.tabbingMode = .disallowed
        window.isOpaque = true

        // Strictly opaque root content view (zero NSVisualEffectView).
        let opaqueRoot = OpaqueDevToolsSurfaceView(role: .hostBackground, frame: initialRect)
        window.contentView = opaqueRoot
        window.center()

        let delegate = DevToolsUndockedWindowDelegate(controller: self)
        undockedWindowDelegate = delegate
        window.delegate = delegate

        undockedWindow = window
        return window
    }

    private func teardownUndockedWindowIfNeeded(reattachContentToContainer: Bool) {
        NSLayoutConstraint.deactivate(undockedContentConstraints)
        undockedContentConstraints.removeAll()

        if let window = undockedWindow {
            isClosingUndockedWindowProgrammatically = true
            window.delegate = nil
            window.makeFirstResponder(nil)
            if reattachContentToContainer {
                ensurePanelContentAttachedToRootContainer()
            } else {
                panelContentView.removeFromSuperview()
            }
            window.orderOut(nil)
            window.contentView = nil
            window.close()
            undockedWindow = nil
            undockedWindowDelegate = nil
            isClosingUndockedWindowProgrammatically = false
        } else if reattachContentToContainer {
            ensurePanelContentAttachedToRootContainer()
        }
    }

    private func ensurePanelContentAttachedToRootContainer() {
        if panelContentView.superview !== rootSurfaceView {
            panelContentView.removeFromSuperview()
            panelContentView.translatesAutoresizingMaskIntoConstraints = false
            rootSurfaceView.addSubview(panelContentView)
        }
    }

    // MARK: - Geometry Resolution

    private func resolvedHostContainerRect() -> CGRect {
        if dockMode == .undocked {
            undockedWindow?.contentView?.layoutSubtreeIfNeeded()
        } else {
            rootSurfaceView.layoutSubtreeIfNeeded()
        }

        let currentBounds = devToolsHostContainerView.bounds
        if currentBounds.width > 1, currentBounds.height > 1 {
            return CGRect(origin: .zero, size: currentBounds.size)
        }

        // Deterministic non-zero fallback when opened prior to first window layout pass or in headless tests.
        let headerAndBorder = DevToolsPanelMetrics.headerHeight + 1
        let divider = DevToolsPanelMetrics.dividerThickness

        switch dockMode {
        case .right:
            let fallbackWidth = max(1, dockedRightWidth - divider)
            let parentHeight = rootSurfaceView.bounds.height > headerAndBorder
                ? rootSurfaceView.bounds.height
                : DevToolsPanelMetrics.defaultUndockedSize.height
            let fallbackHeight = max(1, parentHeight - headerAndBorder)
            return CGRect(x: 0, y: 0, width: fallbackWidth, height: fallbackHeight)

        case .bottom:
            let parentWidth = rootSurfaceView.bounds.width > 1
                ? rootSurfaceView.bounds.width
                : DevToolsPanelMetrics.defaultUndockedSize.width
            let fallbackHeight = max(1, dockedBottomHeight - divider - headerAndBorder)
            return CGRect(x: 0, y: 0, width: parentWidth, height: fallbackHeight)

        case .undocked:
            let contentSize = undockedWindow?.contentView?.bounds.size ?? DevToolsPanelMetrics.defaultUndockedSize
            let fallbackWidth = max(1, contentSize.width)
            let fallbackHeight = max(1, contentSize.height - headerAndBorder)
            return CGRect(x: 0, y: 0, width: fallbackWidth, height: fallbackHeight)
        }
    }

    // MARK: - Header Control States & Actions

    private func updateHeaderControlStates() {
        updateDeviceToolbarButtonAppearance()
        applyHighlight(to: dockRightButton, isSelected: dockMode == .right)
        applyHighlight(to: dockBottomButton, isSelected: dockMode == .bottom)
        applyHighlight(to: undockButton, isSelected: dockMode == .undocked)
        applyHighlight(to: closeButton, isSelected: false)
    }

    private func updateDeviceToolbarButtonAppearance() {
        applyHighlight(to: deviceToolbarButton, isSelected: isDeviceToolbarActive)
    }

    private func applyHighlight(to button: NSButton, isSelected: Bool) {
        if isSelected {
            button.contentTintColor = .controlAccentColor
            button.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
        } else {
            button.contentTintColor = .secondaryLabelColor
            button.layer?.backgroundColor = NSColor.clear.cgColor
        }
    }

    @objc private func handleDeviceToolbarButtonClicked() {
        setDeviceToolbarActive(!isDeviceToolbarActive)
    }

    @objc private func handleDockRightClicked() {
        setDockMode(.right)
    }

    @objc private func handleDockBottomClicked() {
        setDockMode(.bottom)
    }

    @objc private func handleUndockClicked() {
        setDockMode(.undocked)
    }

    @objc private func handleCloseClicked() {
        close()
    }

    private func syncCleanupBox() {
        cleanupBox.update(
            isOpen: isOpen,
            closeHandler: hostBridge.closeEmbeddedDevTools,
            undockedWindow: undockedWindow
        )
    }
}

// MARK: - Private Opaque Adaptive AppKit Surface Views (Zero NSVisualEffectView)

@MainActor
private final class DevToolsRootContainerView: NSView {
    override var isOpaque: Bool { true }
    override var allowsVibrancy: Bool { false }
    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.isOpaque = true
        layer?.masksToBounds = true
        applyAdaptiveColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func updateLayer() {
        applyAdaptiveColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAdaptiveColor()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyAdaptiveColor()
        needsDisplay = true
    }

    private func applyAdaptiveColor() {
        guard let layer else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let color = isDark
            ? NSColor(srgbRed: 0x20 / 255.0, green: 0x21 / 255.0, blue: 0x24 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        layer.isOpaque = true
        layer.backgroundColor = color.cgColor
    }
}

@MainActor
private final class OpaqueDevToolsSurfaceView: NSView {
    enum Role {
        case headerBar
        case hostBackground
    }

    private let role: Role

    override var isOpaque: Bool { true }
    override var allowsVibrancy: Bool { false }
    override var wantsUpdateLayer: Bool { true }

    init(role: Role, frame frameRect: NSRect = .zero) {
        self.role = role
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.isOpaque = true
        applyAdaptiveColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func updateLayer() {
        applyAdaptiveColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAdaptiveColor()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyAdaptiveColor()
        needsDisplay = true
    }

    private func applyAdaptiveColor() {
        guard let layer else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let color: NSColor
        switch role {
        case .headerBar:
            color = isDark
                ? NSColor(srgbRed: 0x28 / 255.0, green: 0x2A / 255.0, blue: 0x2E / 255.0, alpha: 1.0)
                : NSColor(srgbRed: 0xF3 / 255.0, green: 0xF3 / 255.0, blue: 0xF3 / 255.0, alpha: 1.0)
        case .hostBackground:
            color = isDark
                ? NSColor(srgbRed: 0x20 / 255.0, green: 0x21 / 255.0, blue: 0x24 / 255.0, alpha: 1.0)
                : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        }
        layer.isOpaque = true
        layer.backgroundColor = color.cgColor
    }
}

@MainActor
private final class OpaqueDevToolsBorderView: NSView {
    override var isOpaque: Bool { true }
    override var allowsVibrancy: Bool { false }
    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.isOpaque = true
        applyAdaptiveColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func updateLayer() {
        applyAdaptiveColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAdaptiveColor()
        needsDisplay = true
    }

    private func applyAdaptiveColor() {
        guard let layer else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let color = isDark
            ? NSColor(srgbRed: 0x3C / 255.0, green: 0x40 / 255.0, blue: 0x43 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0xDA / 255.0, green: 0xDC / 255.0, blue: 0xE0 / 255.0, alpha: 1.0)
        layer.isOpaque = true
        layer.backgroundColor = color.cgColor
    }
}

/// Strictly opaque CEF `SetAsChild` host view that notifies `DevToolsPanelController`
/// whenever its laid-out bounds change so Chromium DevTools resizes smoothly.
@MainActor
private final class OpaqueDevToolsHostView: NSView {
    var onBoundsDidChange: ((CGSize) -> Void)?

    override var isOpaque: Bool { true }
    override var allowsVibrancy: Bool { false }
    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.isOpaque = true
        applyAdaptiveColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layout() {
        super.layout()
        onBoundsDidChange?(bounds.size)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        onBoundsDidChange?(bounds.size)
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        onBoundsDidChange?(bounds.size)
    }

    override func updateLayer() {
        applyAdaptiveColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAdaptiveColor()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyAdaptiveColor()
        needsDisplay = true
        onBoundsDidChange?(bounds.size)
    }

    private func applyAdaptiveColor() {
        guard let layer else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let color = isDark
            ? NSColor(srgbRed: 0x20 / 255.0, green: 0x21 / 255.0, blue: 0x24 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        layer.isOpaque = true
        layer.backgroundColor = color.cgColor
    }
}
