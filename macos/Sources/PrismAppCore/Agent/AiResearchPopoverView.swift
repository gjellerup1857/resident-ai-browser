import AppKit
import Combine
import PrismCoreService
import SwiftUI

// ============================================================================
// Project Prism for macOS — AI Toolbox Floating Card Panel Controller & View
// ============================================================================
// Pure native borderless AppKit `NSPanel` floating card anchored flush beneath
// the toolbar AI button (6pt gap) and strictly clamped inside the owning browser
// window's horizontal bounds (12pt inset) — replacing arrowed `NSPopover` so it
// never floats detached or overflows onto background windows.

// MARK: - Borderless Floating NSPanel (IME Key-Capable, Non-Activating Chrome)

/// Pure native AppKit borderless floating panel that can become key (allowing
/// `NativeIMETextField` & macOS Taiwan Bopomofo IME composition) without stealing
/// main-window activation or showing a detached `NSPopover` arrow.
@MainActor
public final class AiToolboxFloatingPanel: NSPanel {
    public init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = true
        becomesKeyOnlyIfNeeded = false
        animationBehavior = .utilityWindow
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }
}

/// Non-isolated RAII monitor & notification owner ensuring all AppKit event monitors and
/// window observers are deterministically released under Swift 6 concurrency.
private final class AiToolboxMonitorBox: @unchecked Sendable {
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

// MARK: - Native Floating Card Controller

/// Manages presentation, strict in-window clamped positioning, Taiwan Bopomofo IME key focus,
/// outside-click dismissal, Esc handling, and parent window resize/close tracking for the AI Toolbox.
@MainActor
public final class AiToolboxFloatingPanelController: NSObject, ObservableObject {
    public static let defaultPanelSize = AiResearchPopoverView.preferredPopoverSize
    public static let verticalAnchorGap: CGFloat = 6
    public static let windowHorizontalInset: CGFloat = 12
    public static let rightEdgeLeadAllowance: CGFloat = 16
    public static let screenBottomMargin: CGFloat = 10

    @Published public private(set) var isShown: Bool = false

    /// Called right before presenting the floating panel (e.g. to release Live CEF focus).
    public var onWillPresent: (@MainActor () -> Void)?
    /// Called immediately after the panel closes (e.g. to restore toolbar button highlight).
    public var onDidClose: (@MainActor () -> Void)?

    /// Inspectable live `NSPanel` while presented (for AppKit integration & tests).
    public private(set) var panel: AiToolboxFloatingPanel?
    /// Most recently computed and applied panel frame in screen coordinates.
    public private(set) var currentPanelFrame: NSRect?

    private weak var parentWindow: NSWindow?
    private weak var anchorView: NSView?
    private var panelSize: NSSize = AiToolboxFloatingPanelController.defaultPanelSize
    private let monitorBox = AiToolboxMonitorBox()

    public override init() {
        super.init()
    }

    /// Computes a deterministic floating card frame in macOS screen coordinates:
    /// - Vertically: flush `6pt` below `anchorRectInScreen.minY` (never floating away); safely
    ///   clamped above the bottom of `visibleScreenFrame` if the screen bottom would clip it.
    /// - Horizontally: right-aligned near the toolbar button (`+16pt` allowance) and strictly
    ///   clamped inside `[windowFrameInScreen.minX + 12, windowFrameInScreen.maxX - 12]` (and
    ///   `visibleScreenFrame`), so the card stays 100% inside the browser window and never
    ///   protrudes over background windows.
    public static func computePanelFrame(
        anchorRectInScreen: NSRect,
        windowFrameInScreen: NSRect,
        visibleScreenFrame: NSRect,
        panelSize: NSSize = AiToolboxFloatingPanelController.defaultPanelSize
    ) -> NSRect {
        let horizontalInset = Self.windowHorizontalInset
        let topY = anchorRectInScreen.minY - Self.verticalAnchorGap
        var originY = topY - panelSize.height

        let minY = visibleScreenFrame.minY + Self.screenBottomMargin
        let maxOriginY = max(minY, visibleScreenFrame.maxY - panelSize.height - Self.screenBottomMargin)
        if originY < minY {
            originY = min(minY, maxOriginY)
        } else if originY > maxOriginY {
            originY = maxOriginY
        }

        let idealMaxX = anchorRectInScreen.maxX + Self.rightEdgeLeadAllowance
        let windowRightLimit = windowFrameInScreen.maxX - horizontalInset
        let screenRightLimit = visibleScreenFrame.maxX - horizontalInset
        let rightLimit = min(windowRightLimit, screenRightLimit)
        let clampedMaxX = min(idealMaxX, rightLimit)

        let windowLeftLimit = windowFrameInScreen.minX + horizontalInset
        let screenLeftLimit = visibleScreenFrame.minX + horizontalInset
        let leftLimit = max(windowLeftLimit, screenLeftLimit)

        let originX = max(leftLimit, clampedMaxX - panelSize.width)

        return NSRect(
            x: floor(originX),
            y: floor(originY),
            width: panelSize.width,
            height: panelSize.height
        )
    }

    /// Toggles the floating AI Toolbox card anchored beneath `anchorView`.
    public func toggle(
        relativeTo anchorView: NSView,
        coordinator: IntelligenceWorkspaceCoordinator,
        panelSize: NSSize = AiToolboxFloatingPanelController.defaultPanelSize
    ) {
        if isShown {
            close()
        } else {
            present(relativeTo: anchorView, coordinator: coordinator, panelSize: panelSize)
        }
    }

    /// Presents the borderless floating card flush below `anchorView` and strictly inside its window.
    public func present(
        relativeTo anchorView: NSView,
        coordinator: IntelligenceWorkspaceCoordinator,
        panelSize: NSSize = AiToolboxFloatingPanelController.defaultPanelSize
    ) {
        if isShown {
            close()
        }

        guard let hostWindow = anchorView.window else { return }

        self.parentWindow = hostWindow
        self.anchorView = anchorView
        self.panelSize = panelSize

        onWillPresent?()
        hostWindow.makeFirstResponder(nil)
        NotificationCenter.default.post(
            name: .prismPopoverWillPresentTextInput,
            object: hostWindow
        )

        let frame = computeCurrentFrame(for: anchorView, in: hostWindow, panelSize: panelSize)
        let createdPanel = AiToolboxFloatingPanel(contentRect: frame)
        createdPanel.appearance = hostWindow.effectiveAppearance

        let rootView = AiResearchPopoverView(
            coordinator: coordinator,
            onRequestClose: { [weak self] in
                self?.close()
            }
        )
        let hostingView = IntelligenceSafeHostingView(rootView: rootView)
        hostingView.frame = NSRect(origin: .zero, size: frame.size)
        hostingView.autoresizingMask = [.width, .height]
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.layer?.cornerRadius = 14
        hostingView.layer?.masksToBounds = true
        createdPanel.contentView = hostingView

        hostWindow.addChildWindow(createdPanel, ordered: .above)
        createdPanel.setFrame(frame, display: true)
        createdPanel.alphaValue = 1.0
        createdPanel.makeKeyAndOrderFront(nil)

        self.panel = createdPanel
        self.currentPanelFrame = frame
        self.isShown = true

        installDismissalAndTrackingMonitors(for: createdPanel, parentWindow: hostWindow)
    }

    /// Recomputes and updates the floating panel frame (e.g. when the parent window resizes or moves).
    public func repositionIfShown() {
        guard isShown,
              let panel,
              let hostWindow = parentWindow,
              let anchor = anchorView
        else {
            return
        }
        panel.appearance = hostWindow.effectiveAppearance
        let updated = computeCurrentFrame(for: anchor, in: hostWindow, panelSize: panelSize)
        currentPanelFrame = updated
        panel.setFrame(updated, display: true)
    }

    /// Closes the floating card cleanly, tearing down child-window link and all event monitors.
    public func close() {
        monitorBox.removeAll()

        let closingHostWindow = parentWindow
        let wasShown = isShown

        if let panel {
            closingHostWindow?.removeChildWindow(panel)
            panel.orderOut(nil)
            panel.contentView = nil
        }

        self.panel = nil
        self.currentPanelFrame = nil
        self.parentWindow = nil
        self.anchorView = nil
        self.isShown = false

        if wasShown {
            NotificationCenter.default.post(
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

    /// Testable outside-click evaluator closing the panel whenever a screen-space point falls
    /// outside both the floating card and the toolbar anchor button.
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

    // MARK: - Private Geometry & Monitors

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
        for panel: AiToolboxFloatingPanel,
        parentWindow: NSWindow
    ) {
        monitorBox.removeAll()

        // 1. Local mouse-down monitor: close on clicks outside the card (deferring anchor button to toggle).
        let localClick = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            guard Thread.isMainThread else { return event }
            MainActor.assumeIsolated {
                guard let self else { return }
                let screenPoint: NSPoint
                if let eventWindow = event.window {
                    screenPoint = eventWindow.convertPoint(toScreen: event.locationInWindow)
                } else {
                    screenPoint = NSEvent.mouseLocation
                }
                _ = self.handleMouseDownAtScreenPoint(screenPoint)
            }
            return event
        }
        monitorBox.addEventMonitor(localClick)

        // 2. Global mouse-down monitor: close immediately if user clicks another application.
        let globalClick = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.close()
            }
        }
        monitorBox.addEventMonitor(globalClick)

        // 3. Local Esc monitor: close panel unless a NativeIMETextField is composing marked text.
        let localEsc = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, Thread.isMainThread else { return event }
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return false }
                return self.handleEscapeKeyEvent()
            }
            return consumed ? nil : event
        }
        monitorBox.addEventMonitor(localEsc)

        // 4. Parent window resize / move / close & app deactivation notifications.
        let center = NotificationCenter.default
        let resizeToken = center.addObserver(
            forName: NSWindow.didResizeNotification,
            object: parentWindow,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.repositionIfShown()
            }
        }
        monitorBox.addNotificationToken(resizeToken)

        let moveToken = center.addObserver(
            forName: NSWindow.didMoveNotification,
            object: parentWindow,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.repositionIfShown()
            }
        }
        monitorBox.addNotificationToken(moveToken)

        let closeToken = center.addObserver(
            forName: NSWindow.willCloseNotification,
            object: parentWindow,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.close()
            }
        }
        monitorBox.addNotificationToken(closeToken)

        let resignAppToken = center.addObserver(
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

// MARK: - AI Toolbox Floating Card SwiftUI Root View

/// Flagship native SwiftUI floating card presenting single/cross-tab grounded Q&A with clickable
/// `[來源 N]` pills, Cross-Tab Contradiction Radar, Dark Pattern Detection, 2x2 Page Remodeling,
/// and Silent Video Timeline Assistant.
///
/// Fixed `460 × 440` pt geometry prevents any vertical/horizontal jitter when switching tabs.
public struct AiResearchPopoverView: View {
    /// Canonical fixed card size (`460 × 440` pt) shared by `AiToolboxFloatingPanelController`
    /// and any legacy `NSPopover` callers.
    public static let preferredPopoverSize = NSSize(width: 460, height: 440)

    @ObservedObject private var controller: AiReaderResearchController
    @StateObject private var ownedCoordinator: IntelligenceWorkspaceCoordinator
    private let externalCoordinator: IntelligenceWorkspaceCoordinator?
    private let onRequestClose: (@MainActor () -> Void)?
    @Environment(\.colorScheme) private var colorScheme

    /// Backward-compatible initializer used by legacy callers and existing tests.
    @MainActor
    public init(
        controller: AiReaderResearchController,
        onRequestClose: (@MainActor () -> Void)? = nil
    ) {
        self.controller = controller
        self.externalCoordinator = nil
        self.onRequestClose = onRequestClose
        self._ownedCoordinator = StateObject(
            wrappedValue: IntelligenceWorkspaceCoordinator(
                bridge: controller.bridge,
                researchController: controller
            )
        )
    }

    /// One-line initializer accepting a pre-wired `IntelligenceWorkspaceCoordinator`.
    @MainActor
    public init(
        coordinator: IntelligenceWorkspaceCoordinator,
        onRequestClose: (@MainActor () -> Void)? = nil
    ) {
        self.controller = coordinator.researchController
        self.externalCoordinator = coordinator
        self.onRequestClose = onRequestClose
        self._ownedCoordinator = StateObject(wrappedValue: coordinator)
    }

    private var activeCoordinator: IntelligenceWorkspaceCoordinator {
        externalCoordinator ?? ownedCoordinator
    }

    private var isDark: Bool { colorScheme == .dark }

    private var cardBackground: Color {
        isDark
            ? Color(red: 0x1C / 255.0, green: 0x1E / 255.0, blue: 0x24 / 255.0)
            : Color.white
    }

    private var cardBorder: Color {
        isDark
            ? Color.white.opacity(0.12)
            : Color.black.opacity(0.10)
    }

    private var isAnyEngineWorking: Bool {
        controller.isLoading
            || activeCoordinator.remodelEngine.isWorking
            || activeCoordinator.radarEngine.isScanningTabs
            || activeCoordinator.radarEngine.isScanningXRay
            || activeCoordinator.videoAssistant.isWorking
    }

    private var activePageBadge: (text: String, isProtected: Bool) {
        guard let snap = activeCoordinator.activeTabSnapshot else {
            return ("目前分頁", false)
        }
        let rawURL = snap.url.trimmingCharacters(in: .whitespacesAndNewlines)
        if rawURL.isEmpty || rawURL.lowercased().hasPrefix("prism://") || rawURL.lowercased() == "about:blank" {
            return ("內部頁面", false)
        }
        if activeCoordinator.researchController.bridge.isZeroAiBlocked(url: rawURL) {
            return ("受保護頁面", true)
        }
        if let host = URL(string: rawURL)?.host, !host.isEmpty {
            let cleanHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            return (cleanHost, false)
        }
        return ("網頁", false)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar

            Rectangle()
                .fill(isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.07))
                .frame(height: 1)

            IntelligenceDashboardView(coordinator: activeCoordinator)
                .padding(.horizontal, 14)
                .padding(.top, 11)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(
            width: Self.preferredPopoverSize.width,
            height: Self.preferredPopoverSize.height,
            alignment: .topLeading
        )
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(cardBorder, lineWidth: 1)
        )
    }

    private var headerBar: some View {
        let badge = activePageBadge
        return HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0x63 / 255.0, green: 0x66 / 255.0, blue: 0xF1 / 255.0),
                                Color(red: 0x8B / 255.0, green: 0x5C / 255.0, blue: 0xF6 / 255.0),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 24, height: 24)
                Image(systemName: "sparkles")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
            }

            Text("AI 工具")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(isDark ? Color.white.opacity(0.94) : Color(red: 0x16 / 255.0, green: 0x18 / 255.0, blue: 0x20 / 255.0))
                .lineLimit(1)

            HStack(spacing: 4) {
                if badge.isProtected {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                Text(badge.text)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                badge.isProtected
                    ? Color.orange.opacity(isDark ? 0.20 : 0.14)
                    : (isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)),
                in: Capsule()
            )
            .foregroundStyle(
                badge.isProtected
                    ? (isDark ? Color.orange : Color(red: 0xB4 / 255.0, green: 0x53 / 255.0, blue: 0x09 / 255.0))
                    : (isDark ? Color.white.opacity(0.68) : Color(red: 0x56 / 255.0, green: 0x5D / 255.0, blue: 0x6E / 255.0))
            )

            Spacer(minLength: 6)

            if isAnyEngineWorking {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.82)
            }

            if let onRequestClose {
                Button(action: onRequestClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(isDark ? Color.white.opacity(0.65) : Color(red: 0x5A / 255.0, green: 0x61 / 255.0, blue: 0x70 / 255.0))
                        .frame(width: 24, height: 24)
                        .background(
                            isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.05),
                            in: Circle()
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("關閉 (Esc)")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
