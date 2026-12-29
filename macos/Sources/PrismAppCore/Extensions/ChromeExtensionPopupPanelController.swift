import AppKit
import CefBridge
import SwiftUI

// ============================================================================
// Project Prism for macOS — Native Extension Popup Floating Panel Controller
// ============================================================================
// Pure native borderless AppKit `NSPanel` anchored flush 6pt beneath the
// clicked pinned extension button (or toolbar puzzle button), strictly clamped
// inside the owning browser window's horizontal bounds (12pt inset).
// Embeds an isolated `PrismCefHostHandle` (`CEF_RUNTIME_STYLE_ALLOY`) loading
// `chrome-extension://<id>/<popupPath>` when active in the current CEF runtime,
// or an honest native restart-to-activate card when newly installed.

// MARK: - Borderless Floating NSPanel

/// Pure native AppKit borderless floating panel for Chrome Extension popups.
/// Supports key input for extension forms/IME without stealing main-window activation.
@MainActor
public final class ChromeExtensionPopupFloatingPanel: NSPanel {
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
        becomesKeyOnlyIfNeeded = false
        animationBehavior = .utilityWindow
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }
}

/// Non-isolated RAII monitor & notification owner ensuring deterministic cleanup under Swift 6.
private final class ExtensionPopupMonitorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var eventMonitors: [Any] = []
    private var notificationTokens: [NSObjectProtocol] = []
    private let notificationCenter: NotificationCenter

    init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
    }

    func addEventMonitor(_ monitor: Any?) {
        guard let monitor else { return }
        lock.lock()
        eventMonitors.append(monitor)
        lock.unlock()
    }

    func addNotificationToken(_ token: NSObjectProtocol) {
        lock.lock()
        notificationTokens.append(token)
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        let monitors = eventMonitors
        let tokens = notificationTokens
        eventMonitors.removeAll()
        notificationTokens.removeAll()
        lock.unlock()

        for monitor in monitors {
            NSEvent.removeMonitor(monitor)
        }
        for token in tokens {
            notificationCenter.removeObserver(token)
        }
    }

    deinit {
        removeAll()
    }
}

/// Non-isolated RAII owner for an isolated extension popup `PrismCefHostHandle`.
private final class ExtensionPopupCefHostBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: OpaquePointer?

    init(handle: OpaquePointer) {
        self.handle = handle
    }

    var rawHandle: OpaquePointer? {
        lock.lock()
        defer { lock.unlock() }
        return handle
    }

    func destroy() {
        lock.lock()
        let existing = handle
        handle = nil
        lock.unlock()
        if let existing {
            // Do not steal keyWindow / deactivate the backing main tab's Chromium BrowserList entry
            // when closing the extension popup host.
            prism_cef_host_set_focus_ex(existing, false, false)
            prism_cef_host_destroy(existing)
        }
    }

    deinit {
        destroy()
    }
}

// MARK: - Popup Panel Controller

/// Presents a Brave-style extension popup floating card anchored flush beneath a toolbar button.
@MainActor
public final class ChromeExtensionPopupPanelController: NSObject, ObservableObject {
    /// Taller default size for toolbar extension popups (e.g. Bitwarden) giving ~607pt of
    /// crisp webpage height beneath the 32pt header, matching Chrome/Brave's 600px vault layout.
    public static let defaultPanelSize = NSSize(width: 400, height: 640)
    /// Extended vertical size for `side_panel`-backed extensions (e.g. Muse from Meta).
    public static let sidePanelPopupSize = NSSize(width: 420, height: 680)
    public static let headerHeight: CGFloat = 32
    public static let verticalAnchorGap: CGFloat = 6
    public static let windowHorizontalInset: CGFloat = 12
    public static let screenBottomMargin: CGFloat = 10

    /// Selects the ideal popup dimensions for `record`, giving `side_panel`-only extensions
    /// (such as Muse) extra vertical space while standard action popups (such as Bitwarden)
    /// get the full 400×640 height.
    public static func preferredPanelSize(for record: ChromeExtensionRecord) -> NSSize {
        if record.popupPath == nil, record.sidePanelPath != nil {
            return sidePanelPopupSize
        }
        return defaultPanelSize
    }

    @Published public private(set) var isShown: Bool = false
    @Published public private(set) var activeExtensionID: String?

    /// Called immediately before presenting so the host window can release Live CEF focus.
    public var onWillPresent: (@MainActor () -> Void)?
    /// Called immediately after the popup panel closes.
    public var onDidClose: (@MainActor () -> Void)?
    /// Called when the user clicks "Open in New Tab" in the popup header.
    public var onOpenInNewTab: (@MainActor (String) -> Void)?
    /// Called when the user clicks "Manage Extensions" from an info/fallback card.
    public var onOpenExtensionsSettings: (@MainActor () -> Void)?

    /// Inspectable live `NSPanel` while presented (for AppKit integration & tests).
    public private(set) var panel: ChromeExtensionPopupFloatingPanel?
    /// Most recently computed and applied panel frame in screen coordinates.
    public private(set) var currentPanelFrame: NSRect?
    /// True when the currently open popup is presenting the honest restart-to-activate card.
    public private(set) var isShowingRestartPrompt: Bool = false
    /// `chrome-extension://` URL currently loaded in the isolated CEF host (if any).
    public private(set) var loadedPopupURL: String?

    /// True when an isolated live `PrismCefHostHandle` is mounted inside the popup.
    public var hasLiveCefHost: Bool {
        cefHostBox?.rawHandle != nil
    }

    /// True when the mounted popup host shares the global (non-incognito) `CefRequestContext`
    /// with main browser tabs so extension `chrome.storage`, MV3 Service Worker, and `chrome.tabs`
    /// state stay 100% synchronized.
    public var usesGlobalRequestContext: Bool {
        guard let handle = cefHostBox?.rawHandle else { return false }
        return !prism_cef_host_is_incognito(handle)
    }

    private let manager: ChromeExtensionManager
    private let notificationCenter: NotificationCenter
    private weak var parentWindow: NSWindow?
    private weak var anchorView: NSView?
    private var activeRecord: ChromeExtensionRecord?
    private var panelSize: NSSize = ChromeExtensionPopupPanelController.defaultPanelSize
    private var cefHostBox: ExtensionPopupCefHostBox?
    private weak var mountedCefView: NSView?
    private let monitorBox: ExtensionPopupMonitorBox

    public init(
        manager: ChromeExtensionManager = .shared,
        notificationCenter: NotificationCenter = .default
    ) {
        self.manager = manager
        self.notificationCenter = notificationCenter
        self.monitorBox = ExtensionPopupMonitorBox(notificationCenter: .default)
        super.init()
    }

    /// Computes a deterministic popup panel frame in macOS screen coordinates:
    /// - Vertically: flush `6pt` below `anchorRectInScreen.minY` (clamped safely above screen bottom).
    /// - Horizontally: aligned to the right edge of `anchorRectInScreen` and strictly clamped inside
    ///   `[windowFrameInScreen.minX + 12, windowFrameInScreen.maxX - 12]` and `visibleScreenFrame`.
    public static func computePanelFrame(
        anchorRectInScreen: NSRect,
        windowFrameInScreen: NSRect,
        visibleScreenFrame: NSRect,
        panelSize: NSSize = ChromeExtensionPopupPanelController.defaultPanelSize
    ) -> NSRect {
        let inset = Self.windowHorizontalInset
        let topY = anchorRectInScreen.minY - Self.verticalAnchorGap
        let minY = visibleScreenFrame.minY + Self.screenBottomMargin
        let maxAvailableHeight = max(240, visibleScreenFrame.height - (Self.screenBottomMargin * 2))
        let availableBelowAnchor = topY - minY
        let clampedHeight = floor(
            min(
                panelSize.height,
                availableBelowAnchor >= 360 ? availableBelowAnchor : maxAvailableHeight
            )
        )
        let maxAvailableWidth = max(280, visibleScreenFrame.width - (inset * 2))
        let clampedWidth = floor(min(panelSize.width, maxAvailableWidth))

        var originY = topY - clampedHeight
        let maxOriginY = max(minY, visibleScreenFrame.maxY - clampedHeight - Self.screenBottomMargin)
        if originY < minY {
            originY = min(minY, maxOriginY)
        } else if originY > maxOriginY {
            originY = maxOriginY
        }

        let idealMaxX = anchorRectInScreen.maxX
        let rightLimit = min(windowFrameInScreen.maxX - inset, visibleScreenFrame.maxX - inset)
        let clampedMaxX = min(idealMaxX, rightLimit)
        let leftLimit = max(windowFrameInScreen.minX + inset, visibleScreenFrame.minX + inset)
        let originX = max(leftLimit, clampedMaxX - clampedWidth)

        return NSRect(
            x: floor(originX),
            y: floor(originY),
            width: clampedWidth,
            height: clampedHeight
        )
    }

    /// Toggles the extension popup panel for `record` anchored beneath `anchorView`.
    public func toggle(
        for record: ChromeExtensionRecord,
        relativeTo anchorView: NSView,
        panelSize: NSSize? = nil
    ) {
        if isShown, activeExtensionID == record.id {
            close()
            return
        }
        present(for: record, relativeTo: anchorView, panelSize: panelSize)
    }

    /// Presents the borderless extension popup panel flush beneath `anchorView`.
    public func present(
        for record: ChromeExtensionRecord,
        relativeTo anchorView: NSView,
        panelSize: NSSize? = nil
    ) {
        if isShown {
            close()
        }
        guard let hostWindow = anchorView.window else { return }

        let resolvedPanelSize = panelSize ?? Self.preferredPanelSize(for: record)
        self.parentWindow = hostWindow
        self.anchorView = anchorView
        self.activeRecord = record
        self.activeExtensionID = record.id
        self.panelSize = resolvedPanelSize

        onWillPresent?()
        hostWindow.makeFirstResponder(nil)
        notificationCenter.post(
            name: .prismPopoverWillPresentTextInput,
            object: hostWindow
        )

        let frame = computeCurrentFrame(for: anchorView, in: hostWindow, panelSize: resolvedPanelSize)
        let createdPanel = ChromeExtensionPopupFloatingPanel(contentRect: frame)
        createdPanel.appearance = hostWindow.effectiveAppearance

        let needsRestart = manager.requiresRestartToActivate(record)
        let candidatePopupURL = record.chromeExtensionURLString(relativePath: record.effectivePopupPath)
        let popupURL: String? = candidatePopupURL.flatMap { url in
            AddressBarInputResolver.isChromeExtensionURL(url) ? url : nil
        }
        let canMountLivePopup = !needsRestart && popupURL != nil

        let containerView = ExtensionPopupContainerView(
            frame: NSRect(origin: .zero, size: frame.size),
            record: record,
            canReload: canMountLivePopup,
            canOpenInNewTab: popupURL != nil && !needsRestart,
            onReload: { [weak self] in
                self?.reloadActivePopup()
            },
            onOpenInNewTab: { [weak self] in
                guard let self, let url = popupURL else { return }
                self.close()
                self.onOpenInNewTab?(url)
            },
            onClose: { [weak self] in
                self?.close()
            }
        )
        containerView.autoresizingMask = [.width, .height]

        // Mount and order the floating NSPanel ABOVE the main window & Chrome-runtime tab child
        // window BEFORE creating the CEF host so `bodyHostView.window === createdPanel` and the
        // CEF extension view inherits `.floating` window level & real geometry immediately.
        // Note: `addChildWindow(_:ordered:)` resets child `level` to match `hostWindow.level`,
        // so `.floating` MUST be applied *after* `addChildWindow`.
        createdPanel.contentView = containerView
        hostWindow.addChildWindow(createdPanel, ordered: .above)
        createdPanel.level = .floating
        createdPanel.setFrame(frame, display: true)
        containerView.layoutSubtreeIfNeeded()
        createdPanel.alphaValue = 1.0
        createdPanel.makeKeyAndOrderFront(nil)

        if canMountLivePopup, let popupURL {
            isShowingRestartPrompt = false
            loadedPopupURL = popupURL
            mountIsolatedCefPopup(
                record: record,
                popupURL: popupURL,
                into: containerView.bodyHostView,
                contentSize: NSSize(
                    width: frame.width,
                    height: max(120, frame.height - Self.headerHeight - 1)
                )
            )
        } else {
            isShowingRestartPrompt = needsRestart
            loadedPopupURL = nil
            let fallbackView = ExtensionPopupStatusCardView(
                record: record,
                requiresRestart: needsRestart,
                onRequestRelaunch: { [weak self] in
                    guard let self else { return }
                    let center = self.notificationCenter
                    self.close()
                    center.post(name: .prismRequestAppRelaunch, object: nil)
                },
                onOpenOptions: record.chromeExtensionURLString(relativePath: record.optionsPage).map { optURL in
                    { [weak self] in
                        self?.close()
                        self?.onOpenInNewTab?(optURL)
                    }
                },
                onOpenExtensionsSettings: { [weak self] in
                    self?.close()
                    self?.onOpenExtensionsSettings?()
                }
            )
            let hosting = IntelligenceSafeHostingView(rootView: fallbackView)
            hosting.frame = containerView.bodyHostView.bounds
            hosting.autoresizingMask = [.width, .height]
            containerView.bodyHostView.addSubview(hosting)
        }

        if let cefHandle = cefHostBox?.rawHandle {
            prism_cef_host_set_focus(cefHandle, true)
        }

        self.panel = createdPanel
        self.currentPanelFrame = frame
        self.isShown = true

        installDismissalAndTrackingMonitors(for: createdPanel, parentWindow: hostWindow)
    }

    /// Reloads the currently mounted extension popup WebContents, if any.
    public func reloadActivePopup() {
        guard let handle = cefHostBox?.rawHandle else { return }
        _ = prism_cef_host_reload(handle)
    }

    /// Recomputes and updates the floating panel frame (e.g. when the parent window moves or resizes).
    public func repositionIfShown() {
        guard isShown,
              let panel,
              let hostWindow = parentWindow,
              let anchor = anchorView
        else {
            return
        }
        panel.appearance = hostWindow.effectiveAppearance
        if panel.level != .floating {
            panel.level = .floating
        }
        let updated = computeCurrentFrame(for: anchor, in: hostWindow, panelSize: panelSize)
        currentPanelFrame = updated
        panel.setFrame(updated, display: true)
        if let handle = cefHostBox?.rawHandle {
            prism_cef_host_resize_view(
                handle,
                Double(updated.width),
                Double(max(120, updated.height - Self.headerHeight - 1))
            )
        }
    }

    /// Closes the popup panel cleanly, tearing down the isolated `PrismCefHostHandle` and monitors.
    public func close() {
        monitorBox.removeAll()

        let closingHostWindow = parentWindow
        let wasShown = isShown

        mountedCefView?.removeFromSuperview()
        mountedCefView = nil

        if let box = cefHostBox {
            cefHostBox = nil
            box.destroy()
        }

        if let panel {
            closingHostWindow?.removeChildWindow(panel)
            panel.orderOut(nil)
            panel.contentView = nil
        }

        self.panel = nil
        self.currentPanelFrame = nil
        self.parentWindow = nil
        self.anchorView = nil
        self.activeRecord = nil
        self.activeExtensionID = nil
        self.isShowingRestartPrompt = false
        self.loadedPopupURL = nil
        self.isShown = false

        if wasShown {
            notificationCenter.post(
                name: .prismPopoverDidCloseTextInput,
                object: closingHostWindow
            )
            onDidClose?()
        }
    }

    /// Testable Esc key handler respecting active CJK/Bopomofo `hasMarkedText()` IME composition.
    @discardableResult
    public func handleEscapeKeyEvent() -> Bool {
        guard isShown, let panel else { return false }
        if let editor = panel.firstResponder as? NSTextView, editor.hasMarkedText() {
            return false
        }
        close()
        return true
    }

    /// Testable outside-click evaluator closing the popup when a click falls outside both
    /// the popup panel and the triggering toolbar button.
    @discardableResult
    public func handleMouseDownAtScreenPoint(_ screenPoint: NSPoint) -> Bool {
        guard isShown, let panel else { return false }
        if panel.frame.contains(screenPoint) {
            return false
        }
        if let anchorView, let hostWindow = parentWindow {
            let anchorInWindow = anchorView.convert(anchorView.bounds, to: nil)
            let anchorInScreen = hostWindow.convertToScreen(anchorInWindow)
            if anchorInScreen.contains(screenPoint) {
                return false
            }
        }
        close()
        return true
    }

    // MARK: - Private CEF Host & Monitors

    private func mountIsolatedCefPopup(
        record: ChromeExtensionRecord,
        popupURL: String,
        into bodyHostView: NSView,
        contentSize: NSSize
    ) {
        // Use `prism_cef_host_create` (Global non-incognito `CefRequestContext`) with
        // `target_kind = .sidePanel` and `initial_url = "chrome-extension://..."`.
        // `PrismCefBridge` detects the `chrome-extension://` scheme and launches a dedicated
        // frameless `CEF_RUNTIME_STYLE_CHROME` `CefBrowserView` child window aligned to the
        // floating panel's `.floating` level so MV3 `chrome.storage`, `chrome.runtime`,
        // `chrome.tabs`, and `chrome.sidePanel` APIs work 1:1 (e.g. Bitwarden & Muse from Meta).
        let targetID = "ext-popup-\(record.id)"
        let createdHandle: OpaquePointer? = targetID.withCString { tidPtr in
            popupURL.withCString { urlPtr in
                let config = PrismCefHostConfig(
                    target_kind: .sidePanel,
                    target_id: tidPtr,
                    initial_url: urlPtr,
                    width: Double(contentSize.width),
                    height: Double(contentSize.height)
                )
                return prism_cef_host_create(config)
            }
        }
        guard let handle = createdHandle else { return }

        let box = ExtensionPopupCefHostBox(handle: handle)
        self.cefHostBox = box

        // Always lock extension popups to neutral 100% zoom so browser page zoom and
        // font scaling preferences never distort Bitwarden / Muse layouts.
        prism_cef_host_set_zoom_level(handle, 0.0)

        if let hostView = prism_cef_host_get_view(handle) {
            hostView.translatesAutoresizingMaskIntoConstraints = false
            bodyHostView.addSubview(hostView)
            NSLayoutConstraint.activate([
                hostView.leadingAnchor.constraint(equalTo: bodyHostView.leadingAnchor),
                hostView.trailingAnchor.constraint(equalTo: bodyHostView.trailingAnchor),
                hostView.topAnchor.constraint(equalTo: bodyHostView.topAnchor),
                hostView.bottomAnchor.constraint(equalTo: bodyHostView.bottomAnchor),
            ])
            self.mountedCefView = hostView
            prism_cef_host_resize_view(handle, Double(contentSize.width), Double(contentSize.height))
        }
    }

    private func computeCurrentFrame(
        for anchorView: NSView,
        in hostWindow: NSWindow,
        panelSize: NSSize
    ) -> NSRect {
        let anchorInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let anchorInScreen = hostWindow.convertToScreen(anchorInWindow)
        let visibleScreen = hostWindow.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? hostWindow.frame
        return Self.computePanelFrame(
            anchorRectInScreen: anchorInScreen,
            windowFrameInScreen: hostWindow.frame,
            visibleScreenFrame: visibleScreen,
            panelSize: panelSize
        )
    }

    private func installDismissalAndTrackingMonitors(
        for panel: ChromeExtensionPopupFloatingPanel,
        parentWindow: NSWindow
    ) {
        monitorBox.removeAll()

        let localClick = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            guard Thread.isMainThread else { return event }
            MainActor.assumeIsolated {
                guard let self, let activePanel = self.panel else { return }
                if let eventWindow = event.window {
                    // Walk the parent chain so clicks inside nested Chromium `<select>` or
                    // context popups owned by the extension's child `CefWindow` never dismiss
                    // the active extension popup panel.
                    var ancestor: NSWindow? = eventWindow
                    var depth = 0
                    while let current = ancestor, depth < 8 {
                        if current === activePanel {
                            return
                        }
                        ancestor = current.parent
                        depth += 1
                    }
                    let typeName = String(describing: type(of: eventWindow))
                    if typeName.contains("Menu") {
                        return
                    }
                    let screenPoint = eventWindow.convertPoint(toScreen: event.locationInWindow)
                    _ = self.handleMouseDownAtScreenPoint(screenPoint)
                } else {
                    _ = self.handleMouseDownAtScreenPoint(NSEvent.mouseLocation)
                }
            }
            return event
        }
        monitorBox.addEventMonitor(localClick)

        let globalClick = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.close()
            }
        }
        monitorBox.addEventMonitor(globalClick)

        let localEsc = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, Thread.isMainThread else { return event }
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return false }
                return self.handleEscapeKeyEvent()
            }
            return consumed ? nil : event
        }
        monitorBox.addEventMonitor(localEsc)

        let systemCenter = NotificationCenter.default
        let resizeToken = systemCenter.addObserver(
            forName: NSWindow.didResizeNotification,
            object: parentWindow,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.repositionIfShown()
            }
        }
        monitorBox.addNotificationToken(resizeToken)

        let moveToken = systemCenter.addObserver(
            forName: NSWindow.didMoveNotification,
            object: parentWindow,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.repositionIfShown()
            }
        }
        monitorBox.addNotificationToken(moveToken)

        let closeToken = systemCenter.addObserver(
            forName: NSWindow.willCloseNotification,
            object: parentWindow,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.close()
            }
        }
        monitorBox.addNotificationToken(closeToken)

        let resignAppToken = systemCenter.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.close()
            }
        }
        monitorBox.addNotificationToken(resignAppToken)
    }
}

// MARK: - Pure AppKit Popup Chrome Container (No NSVisualEffectView Over CEF)

@MainActor
private final class ExtensionPopupContainerView: NSView {
    let bodyHostView = NSView()

    private let headerBar = NSView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let reloadButton = NSButton()
    private let openInTabButton = NSButton()
    private let closeButton = NSButton()
    private let dividerView = NSView()

    private let onReload: () -> Void
    private let onOpenInNewTab: () -> Void
    private let onClose: () -> Void

    init(
        frame frameRect: NSRect,
        record: ChromeExtensionRecord,
        canReload: Bool,
        canOpenInNewTab: Bool,
        onReload: @escaping () -> Void,
        onOpenInNewTab: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.onReload = onReload
        self.onOpenInNewTab = onOpenInNewTab
        self.onClose = onClose
        super.init(frame: frameRect)
        setupHierarchy(
            record: record,
            canReload: canReload,
            canOpenInNewTab: canOpenInNewTab
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isOpaque: Bool { true }
    override var allowsVibrancy: Bool { false }

    private func setupHierarchy(
        record: ChromeExtensionRecord,
        canReload: Bool,
        canOpenInNewTab: Bool
    ) {
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        layer?.borderWidth = 1

        headerBar.wantsLayer = true
        headerBar.translatesAutoresizingMaskIntoConstraints = false

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        if let iconPath = record.iconPath, let image = NSImage(contentsOfFile: iconPath) {
            image.size = NSSize(width: 16, height: 16)
            iconView.image = image
        } else {
            iconView.image = NSImage(
                systemSymbolName: "puzzlepiece.extension",
                accessibilityDescription: record.name
            )?.withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
            iconView.contentTintColor = .secondaryLabelColor
        }

        titleLabel.stringValue = record.name
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        configureHeaderIconButton(
            reloadButton,
            symbol: "arrow.clockwise",
            tooltip: "重新整理擴充功能視窗",
            action: #selector(handleReload)
        )
        reloadButton.isHidden = !canReload

        configureHeaderIconButton(
            openInTabButton,
            symbol: "arrow.up.right.square",
            tooltip: "在新分頁開啟",
            action: #selector(handleOpenInTab)
        )
        openInTabButton.isHidden = !canOpenInNewTab

        configureHeaderIconButton(
            closeButton,
            symbol: "xmark",
            tooltip: "關閉",
            action: #selector(handleClose)
        )

        dividerView.wantsLayer = true
        dividerView.translatesAutoresizingMaskIntoConstraints = false

        // Opaque non-vibrant container directly hosting CEF WebContents or fallback view.
        bodyHostView.wantsLayer = true
        bodyHostView.translatesAutoresizingMaskIntoConstraints = false

        headerBar.addSubview(iconView)
        headerBar.addSubview(titleLabel)
        headerBar.addSubview(reloadButton)
        headerBar.addSubview(openInTabButton)
        headerBar.addSubview(closeButton)

        addSubview(headerBar)
        addSubview(dividerView)
        addSubview(bodyHostView)

        NSLayoutConstraint.activate([
            headerBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerBar.topAnchor.constraint(equalTo: topAnchor),
            headerBar.heightAnchor.constraint(equalToConstant: ChromeExtensionPopupPanelController.headerHeight),

            iconView.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 7),
            titleLabel.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: reloadButton.leadingAnchor, constant: -6),

            closeButton.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -6),
            closeButton.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 22),
            closeButton.heightAnchor.constraint(equalToConstant: 22),

            openInTabButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -2),
            openInTabButton.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            openInTabButton.widthAnchor.constraint(equalToConstant: 22),
            openInTabButton.heightAnchor.constraint(equalToConstant: 22),

            reloadButton.trailingAnchor.constraint(equalTo: openInTabButton.leadingAnchor, constant: -2),
            reloadButton.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            reloadButton.widthAnchor.constraint(equalToConstant: 22),
            reloadButton.heightAnchor.constraint(equalToConstant: 22),

            dividerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            dividerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            dividerView.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            dividerView.heightAnchor.constraint(equalToConstant: 1),

            bodyHostView.leadingAnchor.constraint(equalTo: leadingAnchor),
            bodyHostView.trailingAnchor.constraint(equalTo: trailingAnchor),
            bodyHostView.topAnchor.constraint(equalTo: dividerView.bottomAnchor),
            bodyHostView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        applyAppearance()
    }

    private func configureHeaderIconButton(
        _ button: NSButton,
        symbol: String,
        tooltip: String,
        action: Selector
    ) {
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 5
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
        button.toolTip = tooltip
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let bgColor = isDark
            ? NSColor(srgbRed: 0x1E / 255.0, green: 0x1F / 255.0, blue: 0x26 / 255.0, alpha: 1.0)
            : NSColor.white
        let headerBg = isDark
            ? NSColor(srgbRed: 0x24 / 255.0, green: 0x26 / 255.0, blue: 0x2F / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0xF8 / 255.0, green: 0xF9 / 255.0, blue: 0xFB / 255.0, alpha: 1.0)
        let borderColor = isDark
            ? NSColor.white.withAlphaComponent(0.12)
            : NSColor.black.withAlphaComponent(0.11)
        let dividerColor = isDark
            ? NSColor.white.withAlphaComponent(0.08)
            : NSColor.black.withAlphaComponent(0.08)
        let textColor = isDark
            ? NSColor(srgbRed: 0xEE / 255.0, green: 0xF0 / 255.0, blue: 0xF5 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0x1C / 255.0, green: 0x1E / 255.0, blue: 0x24 / 255.0, alpha: 1.0)
        let iconTint = isDark
            ? NSColor(srgbRed: 0xA4 / 255.0, green: 0xA8 / 255.0, blue: 0xB6 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0x57 / 255.0, green: 0x5C / 255.0, blue: 0x68 / 255.0, alpha: 1.0)

        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = bgColor.cgColor
            self.layer?.borderColor = borderColor.cgColor
            self.headerBar.layer?.backgroundColor = headerBg.cgColor
            self.dividerView.layer?.backgroundColor = dividerColor.cgColor
            self.bodyHostView.layer?.backgroundColor = bgColor.cgColor
        }
        titleLabel.textColor = textColor
        reloadButton.contentTintColor = iconTint
        openInTabButton.contentTintColor = iconTint
        closeButton.contentTintColor = iconTint
    }

    @objc private func handleReload() {
        onReload()
    }

    @objc private func handleOpenInTab() {
        onOpenInNewTab()
    }

    @objc private func handleClose() {
        onClose()
    }
}

// MARK: - Honest Native Restart / Info Card View

@MainActor
private struct ExtensionPopupStatusCardView: View {
    @Environment(\.colorScheme) private var colorScheme

    let record: ChromeExtensionRecord
    let requiresRestart: Bool
    let onRequestRelaunch: () -> Void
    let onOpenOptions: (() -> Void)?
    let onOpenExtensionsSettings: () -> Void

    private var isDark: Bool { colorScheme == .dark }

    private var backgroundColor: Color {
        isDark
            ? Color(red: 0x1E / 255.0, green: 0x1F / 255.0, blue: 0x26 / 255.0)
            : Color.white
    }

    private var primaryText: Color {
        isDark ? Color(red: 0.93, green: 0.94, blue: 0.96) : Color(red: 0.11, green: 0.12, blue: 0.15)
    }

    private var secondaryText: Color {
        isDark ? Color(red: 0.65, green: 0.67, blue: 0.73) : Color(red: 0.40, green: 0.42, blue: 0.48)
    }

    private var brandIndigo: Color {
        isDark ? Color(red: 0.49, green: 0.51, blue: 0.98) : Color(red: 0.37, green: 0.38, blue: 0.90)
    }

    var body: some View {
        VStack(spacing: 16) {
            Spacer(minLength: 24)

            if let iconPath = record.iconPath, let nsImage = NSImage(contentsOfFile: iconPath) {
                Image(nsImage: nsImage)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(brandIndigo.opacity(0.14))
                        .frame(width: 48, height: 48)
                    Image(systemName: "puzzlepiece.extension.fill")
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(brandIndigo)
                }
            }

            VStack(spacing: 6) {
                Text(requiresRestart ? "需重新啟動 Prism 以啟動背景服務" : record.name)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(primaryText)
                    .multilineTextAlignment(.center)

                Text(
                    requiresRestart
                        ? "「\(record.name)」剛完成安裝，重新啟動後即可在工具列直接開啟其原生介面與背景服務。"
                        : "此擴充功能未提供工具列彈出介面，可於選項或擴充功能管理頁面進行設定。"
                )
                .font(.system(size: 12))
                .foregroundStyle(secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 24)

            VStack(spacing: 8) {
                if requiresRestart {
                    Button {
                        onRequestRelaunch()
                    } label: {
                        Text("立即重新啟動（保留所有分頁）")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 34)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(brandIndigo)
                            )
                    }
                    .buttonStyle(.plain)
                }

                if let onOpenOptions {
                    Button {
                        onOpenOptions()
                    } label: {
                        Text("開啟擴充功能選項")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(primaryText)
                            .frame(maxWidth: .infinity)
                            .frame(height: 32)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(secondaryText.opacity(0.32), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    onOpenExtensionsSettings()
                } label: {
                    Text("管理擴充功能")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(secondaryText)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 28)

            Spacer(minLength: 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(backgroundColor)
        .environment(\.dynamicTypeSize, .large)
    }
}
