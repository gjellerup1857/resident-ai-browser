import AppKit
import PrismCoreService
import SwiftUI

@MainActor
public protocol BrowserWindowControllerDelegate: AnyObject {
    func browserWindowControllerDidRequestNewWindow(_ controller: BrowserWindowController)
    func browserWindowController(_ controller: BrowserWindowController, didRequestSettingsTab tab: SettingsTab?)
    func browserWindowControllerWillClose(_ controller: BrowserWindowController)
}

/// Pure native Swift 6 + AppKit browser window with Unified Titlebar, `NSVisualEffectView`
/// vibrancy, isolated `TabManager` + `CefBridge` hosts, SwiftUI Shields `NSPopover`,
/// trackpad swipe navigation, and persistent `GUARD RELAXED` indicator.
@MainActor
public final class BrowserWindowController: NSWindowController,
    NSWindowDelegate,
    TabManagerDelegate,
    TabStripViewDelegate,
    UnifiedToolbarViewDelegate,
    BrowserMenuActions
{
    public let windowID = UUID()
    public let coreService: PrismCoreService
    public let tabManager: TabManager
    public weak var delegate: BrowserWindowControllerDelegate?

    public let toolbarView = UnifiedToolbarView()
    public let tabStripView = TabStripView()
    public let webContentContainer = WebContentContainerView()

    private let rootVisualEffect = NSVisualEffectView()
    private let notificationCenter: NotificationCenter
    private var securityObserver: NSObjectProtocol?
    private var shieldsPopover: NSPopover?
    private var shieldsPopoverViewModel: ShieldsPopoverViewModel?
    private var hasCleanedUpOnClose = false

    public var isGuardRelaxedBadgeVisible: Bool {
        toolbarView.isGuardRelaxedBadgeVisible
    }

    public init(
        coreService: PrismCoreService,
        initialURL: String = AddressBarInputResolver.defaultHomeURL,
        notificationCenter: NotificationCenter = .default
    ) {
        self.coreService = coreService
        self.tabManager = TabManager(windowID: windowID, coreService: coreService)
        self.notificationCenter = notificationCenter

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 840),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Project Prism"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.minSize = NSSize(width: 720, height: 480)
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)

        window.delegate = self
        tabManager.delegate = self
        tabStripView.delegate = self
        toolbarView.delegate = self

        setupWindowContent(in: window)
        configureWebContainerCallbacks()
        subscribeToSecurityPolicyUpdates()
        refreshGuardRelaxedBadge(animated: false)

        tabManager.createTab(url: initialURL, select: true)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setupWindowContent(in window: NSWindow) {
        rootVisualEffect.material = .sidebar
        rootVisualEffect.blendingMode = .behindWindow
        rootVisualEffect.state = .followsWindowActiveState
        rootVisualEffect.translatesAutoresizingMaskIntoConstraints = false

        let contentView = NSView(frame: window.contentRect(forFrameRect: window.frame))
        window.contentView = contentView

        contentView.addSubview(rootVisualEffect)
        rootVisualEffect.addSubview(toolbarView)
        rootVisualEffect.addSubview(tabStripView)
        rootVisualEffect.addSubview(webContentContainer)

        NSLayoutConstraint.activate([
            rootVisualEffect.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            rootVisualEffect.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            rootVisualEffect.topAnchor.constraint(equalTo: contentView.topAnchor),
            rootVisualEffect.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            toolbarView.leadingAnchor.constraint(equalTo: rootVisualEffect.leadingAnchor),
            toolbarView.trailingAnchor.constraint(equalTo: rootVisualEffect.trailingAnchor),
            toolbarView.topAnchor.constraint(equalTo: rootVisualEffect.topAnchor),
            toolbarView.heightAnchor.constraint(equalToConstant: 46),

            tabStripView.leadingAnchor.constraint(equalTo: rootVisualEffect.leadingAnchor),
            tabStripView.trailingAnchor.constraint(equalTo: rootVisualEffect.trailingAnchor),
            tabStripView.topAnchor.constraint(equalTo: toolbarView.bottomAnchor),
            tabStripView.heightAnchor.constraint(equalToConstant: 36),

            webContentContainer.leadingAnchor.constraint(equalTo: rootVisualEffect.leadingAnchor),
            webContentContainer.trailingAnchor.constraint(equalTo: rootVisualEffect.trailingAnchor),
            webContentContainer.topAnchor.constraint(equalTo: tabStripView.bottomAnchor),
            webContentContainer.bottomAnchor.constraint(equalTo: rootVisualEffect.bottomAnchor),
        ])
    }

    private func configureWebContainerCallbacks() {
        webContentContainer.onSwipeBack = { [weak self] in
            self?.tabManager.goBackActiveTab()
        }
        webContentContainer.onSwipeForward = { [weak self] in
            self?.tabManager.goForwardActiveTab()
        }
        webContentContainer.onEmergencyCancelAgent = { [weak self] in
            self?.triggerEmergencyAgentCancel()
        }
    }

    private func subscribeToSecurityPolicyUpdates() {
        securityObserver = notificationCenter.addObserver(
            forName: SecurityPolicyBroadcast.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshGuardRelaxedBadge(animated: true)
            }
        }
    }

    /// Synchronizes the orange-red `GUARD RELAXED` toolbar badge directly against Rust `PrismCoreService`.
    public func refreshGuardRelaxedBadge(animated: Bool = true) {
        let relaxed = coreService.isGuardRelaxed()
        toolbarView.setGuardRelaxedVisible(relaxed, animated: animated)
    }

    /// Immediately aborts any active agent run (< 100ms hardware Esc takeover invariant).
    public func triggerEmergencyAgentCancel() {
        coreService.cancelActiveAgent()
    }

    /// Sprint 3 clean extension hook for attaching the future 44px Native Side Panel Rail.
    public func attachSidePanelSlot(_ provider: SidePanelSlotProviding?) {
        webContentContainer.attachSidePanelSlot(provider)
    }

    /// Creates a `ShieldsPopoverViewModel` bound to the active tab and real SQLite-backed `PrismCoreService`.
    public func makeActiveShieldsPopoverViewModel() -> ShieldsPopoverViewModel {
        let active = tabManager.activeTab
        let origin = active?.currentOrigin ?? AddressBarInputResolver.blankURL
        let blocked = active?.blockedCount ?? 0

        let viewModel = ShieldsPopoverViewModel(
            origin: origin,
            blockedCount: blocked,
            coreService: coreService
        ) { [weak self] updatedOrigin, newMode in
            guard let self else { return }
            self.tabManager.applyShieldModeUpdate(origin: updatedOrigin, mode: newMode)
            self.syncToolbarWithActiveTab()
        }
        return viewModel
    }

    public func toggleShieldsPopover(relativeTo anchorView: NSView? = nil) {
        if let existing = shieldsPopover, existing.isShown {
            existing.performClose(nil)
            return
        }

        let viewModel = makeActiveShieldsPopoverViewModel()
        shieldsPopoverViewModel = viewModel

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = NSHostingController(rootView: ShieldsPopoverView(viewModel: viewModel))
        shieldsPopover = popover

        let targetAnchor = anchorView ?? toolbarView.shieldsAnchorView
        if targetAnchor.window != nil {
            popover.show(relativeTo: targetAnchor.bounds, of: targetAnchor, preferredEdge: .minY)
        }
    }

    private func syncToolbarWithActiveTab() {
        guard let active = tabManager.activeTab else {
            toolbarView.updateNavigationState(
                url: "",
                canGoBack: false,
                canGoForward: false,
                isLoading: false,
                blockedCount: 0,
                shieldMode: .standard
            )
            return
        }

        toolbarView.updateNavigationState(
            url: active.url,
            canGoBack: active.canGoBack,
            canGoForward: active.canGoForward,
            isLoading: active.isLoading,
            blockedCount: active.blockedCount,
            shieldMode: active.shieldMode
        )

        if let popoverVM = shieldsPopoverViewModel, popoverVM.origin == active.currentOrigin {
            popoverVM.updateBlockedCount(active.blockedCount)
        }
    }

    public func performCleanupOnClose() {
        guard !hasCleanedUpOnClose else { return }
        hasCleanedUpOnClose = true

        if let securityObserver {
            notificationCenter.removeObserver(securityObserver)
            self.securityObserver = nil
        }
        shieldsPopover?.close()
        shieldsPopover = nil
        shieldsPopoverViewModel = nil
        tabManager.teardownAllTabs()
        delegate?.browserWindowControllerWillClose(self)
    }

    // MARK: - NSWindowDelegate

    public func windowDidBecomeKey(_ notification: Notification) {
        refreshGuardRelaxedBadge(animated: false)
    }

    public func windowWillClose(_ notification: Notification) {
        performCleanupOnClose()
    }

    // MARK: - Standard macOS Responder Chain Actions (`BrowserMenuActions`)

    @objc public func prismNewWindow(_ sender: Any?) {
        delegate?.browserWindowControllerDidRequestNewWindow(self)
    }

    @objc public func prismNewTab(_ sender: Any?) {
        tabManager.createTab(url: AddressBarInputResolver.defaultHomeURL, select: true)
        toolbarView.focusAddressBar()
    }

    @objc public func prismCloseTab(_ sender: Any?) {
        tabManager.closeActiveTab()
    }

    @objc public func prismFocusAddressBar(_ sender: Any?) {
        toolbarView.focusAddressBar()
    }

    @objc public func prismReloadPage(_ sender: Any?) {
        tabManager.reloadActiveTab()
    }

    @objc public func prismGoBack(_ sender: Any?) {
        tabManager.goBackActiveTab()
    }

    @objc public func prismGoForward(_ sender: Any?) {
        tabManager.goForwardActiveTab()
    }

    @objc public func prismSelectTabByShortcut(_ sender: Any?) {
        guard let menuItem = sender as? NSMenuItem else { return }
        tabManager.selectTab(shortcutNumber: menuItem.tag)
    }

    @objc public func prismOpenSettings(_ sender: Any?) {
        delegate?.browserWindowController(self, didRequestSettingsTab: nil)
    }

    @objc public func prismEmergencyCancelAgent(_ sender: Any?) {
        triggerEmergencyAgentCancel()
    }

    public override func cancelOperation(_ sender: Any?) {
        triggerEmergencyAgentCancel()
    }

    // MARK: - TabManagerDelegate

    public func tabManager(_ manager: TabManager, didAddTab tab: TabItem, selected: Bool) {
        if let hostView = tab.hostView {
            webContentContainer.mountView(hostView, forTabID: tab.id, makeActive: selected)
        }
        tabStripView.syncTabs(manager.stripSnapshots(), animated: false)
    }

    public func tabManager(_ manager: TabManager, didSelectTab tab: TabItem?) {
        if let tab {
            webContentContainer.showTab(tab.id)
            window?.title = tab.title
        }
        tabStripView.syncTabs(manager.stripSnapshots(), animated: true)
        syncToolbarWithActiveTab()
    }

    public func tabManager(_ manager: TabManager, didUpdateTab tab: TabItem) {
        tabStripView.updateTab(manager.snapshot(for: tab), animated: false)
        if manager.selectedTabID == tab.id {
            window?.title = tab.title
            syncToolbarWithActiveTab()
        }
    }

    public func tabManager(_ manager: TabManager, didCloseTabWithID id: UUID) {
        webContentContainer.unmountTab(id)
        tabStripView.syncTabs(manager.stripSnapshots(), animated: false)
    }

    public func tabManagerDidCloseLastTab(_ manager: TabManager) {
        // Closing the final tab closes the browser window cleanly.
        if let window {
            window.close()
        }
        performCleanupOnClose()
    }

    // MARK: - TabStripViewDelegate

    public func tabStripView(_ view: TabStripView, didSelectTabWithID id: UUID) {
        tabManager.selectTab(id: id)
    }

    public func tabStripView(_ view: TabStripView, didCloseTabWithID id: UUID) {
        tabManager.closeTab(id: id)
    }

    public func tabStripViewDidRequestNewTab(_ view: TabStripView) {
        prismNewTab(view)
    }

    // MARK: - UnifiedToolbarViewDelegate

    public func toolbarDidRequestBack(_ toolbar: UnifiedToolbarView) {
        tabManager.goBackActiveTab()
    }

    public func toolbarDidRequestForward(_ toolbar: UnifiedToolbarView) {
        tabManager.goForwardActiveTab()
    }

    public func toolbarDidRequestReload(_ toolbar: UnifiedToolbarView) {
        tabManager.reloadActiveTab()
    }

    public func toolbar(_ toolbar: UnifiedToolbarView, didSubmitAddressInput input: String) {
        tabManager.navigateActiveTab(to: input)
    }

    public func toolbar(_ toolbar: UnifiedToolbarView, didClickShieldsButton anchorView: NSView) {
        toggleShieldsPopover(relativeTo: anchorView)
    }

    public func toolbarDidClickGuardRelaxedBadge(_ toolbar: UnifiedToolbarView) {
        delegate?.browserWindowController(self, didRequestSettingsTab: .security)
    }

    public func toolbarDidClickSettingsButton(_ toolbar: UnifiedToolbarView) {
        delegate?.browserWindowController(self, didRequestSettingsTab: nil)
    }

    public func toolbarDidTriggerEmergencyCancel(_ toolbar: UnifiedToolbarView) {
        triggerEmergencyAgentCancel()
    }
}
