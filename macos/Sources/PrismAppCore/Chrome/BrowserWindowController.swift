import AppKit
import PrismCoreService
import SwiftUI

@MainActor
public protocol BrowserWindowControllerDelegate: AnyObject {
    func browserWindowControllerDidRequestNewWindow(_ controller: BrowserWindowController)
    func browserWindowController(_ controller: BrowserWindowController, didRequestSettingsTab tab: SettingsTab?)
    func browserWindowControllerWillClose(_ controller: BrowserWindowController)
}

/// Non-isolated observer container guaranteeing `NotificationCenter` tokens are always removed
/// even if a `BrowserWindowController` is deallocated without an explicit `performCleanupOnClose()`.
private final class WindowNotificationObserverBox: @unchecked Sendable {
    private let lock = NSLock()
    private let center: NotificationCenter
    private var tokens: [NSObjectProtocol] = []

    init(center: NotificationCenter) {
        self.center = center
    }

    func add(_ token: NSObjectProtocol) {
        lock.lock()
        tokens.append(token)
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        let current = tokens
        tokens.removeAll()
        lock.unlock()
        for token in current {
            center.removeObserver(token)
        }
    }

    deinit {
        removeAll()
    }
}

/// Scoped per-`PrismCoreService` registry so secondary windows opened via `Cmd+N` (`WindowManager`)
/// automatically inherit the owning app's unforgeable `RedActionConfirmationPresenting` handler
/// without introducing cross-test global state pollution.
private final class CoreServiceRedActionPresenterRegistry: @unchecked Sendable {
    static let shared = CoreServiceRedActionPresenterRegistry()

    private struct Entry {
        weak var coreService: PrismCoreService?
        var presenter: any RedActionConfirmationPresenting
    }

    private let lock = NSLock()
    private var entries: [ObjectIdentifier: Entry] = [:]

    func register(
        _ presenter: (any RedActionConfirmationPresenting)?,
        for coreService: PrismCoreService
    ) {
        let key = ObjectIdentifier(coreService)
        lock.lock()
        defer { lock.unlock() }
        pruneDeadLocked()
        if let presenter {
            entries[key] = Entry(coreService: coreService, presenter: presenter)
        } else {
            entries.removeValue(forKey: key)
        }
    }

    func presenter(for coreService: PrismCoreService) -> (any RedActionConfirmationPresenting)? {
        let key = ObjectIdentifier(coreService)
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[key], entry.coreService != nil else {
            entries.removeValue(forKey: key)
            return nil
        }
        return entry.presenter
    }

    private func pruneDeadLocked() {
        entries = entries.filter { $0.value.coreService != nil }
    }
}

/// Pure native Swift 6 + AppKit browser window with Unified Titlebar, `NSVisualEffectView`
/// vibrancy, isolated `TabManager` + stateful hibernation, 44px Native Side Panel Rail,
/// `LiveActionOverlayView` + `DualTargetCdpBridge` + `AiReaderResearchController`,
/// SwiftUI Shields `NSPopover`, trackpad swipe navigation, and persistent `GUARD RELAXED` indicator.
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
    public let sidePanelController: SidePanelController
    public let liveActionOverlayView = LiveActionOverlayView()
    public let dualTargetCdpBridge: DualTargetCdpBridge
    public let aiReaderController: AiReaderResearchController
    public let liveActionCoordinator: LiveActionAgentCoordinator
    public weak var delegate: BrowserWindowControllerDelegate?

    public let toolbarView = UnifiedToolbarView()
    public let tabStripView = TabStripView()
    public let webContentContainer = WebContentContainerView()

    /// Most recent main-tab citation highlight event applied via `[來源 N]` click navigation.
    public private(set) var lastMainTabHighlightEvent: SourceHighlightEvent?
    /// Optional provider supplying extracted reader Markdown in bridge-host-only environments.
    public var readerMarkdownFallbackProvider: (@MainActor (String) -> String?)?

    private let rootVisualEffect = NSVisualEffectView()
    private let notificationCenter: NotificationCenter
    private let observerBox: WindowNotificationObserverBox
    private var dualTargetHostProvider: ClosureDualTargetHostProvider?
    private var shieldsPopover: NSPopover?
    private var shieldsPopoverViewModel: ShieldsPopoverViewModel?
    private var aiResearchPopover: NSPopover?
    private var hasCleanedUpOnClose = false

    /// Registers a `RedActionConfirmationPresenting` handler scoped specifically to `coreService`
    /// so every window opened for that service (including `Cmd+N` secondary windows) inherits it.
    public static func registerRedActionPresenter(
        _ presenter: (any RedActionConfirmationPresenting)?,
        for coreService: PrismCoreService
    ) {
        CoreServiceRedActionPresenterRegistry.shared.register(presenter, for: coreService)
    }

    public var isGuardRelaxedBadgeVisible: Bool {
        toolbarView.isGuardRelaxedBadgeVisible
    }

    public init(
        coreService: PrismCoreService,
        initialURL: String = AddressBarInputResolver.defaultHomeURL,
        notificationCenter: NotificationCenter = .default,
        hibernationCoordinator: TabHibernationCoordinator? = nil,
        redActionPresenter: (any RedActionConfirmationPresenting)? = nil
    ) {
        self.coreService = coreService
        self.notificationCenter = notificationCenter
        self.observerBox = WindowNotificationObserverBox(center: notificationCenter)

        let tabs = TabManager(
            windowID: windowID,
            coreService: coreService,
            hibernationCoordinator: hibernationCoordinator
        )
        self.tabManager = tabs

        // Keep initial side-panel layout `.disabled` so cold start allocates zero extra CEF hosts
        // until the user opens the 44px rail or toggles it on from Settings.
        let sidePanel = SidePanelController(
            coreService: coreService,
            isFeatureEnabled: true,
            initialLayoutMode: .disabled,
            initialAiReadEnabled: true,
            notificationCenter: notificationCenter
        )
        self.sidePanelController = sidePanel

        let effectiveRedActionPresenter = redActionPresenter
            ?? CoreServiceRedActionPresenterRegistry.shared.presenter(for: coreService)
        let cdpBridge = DualTargetCdpBridge(
            coreService: coreService,
            hostProvider: nil,
            redActionPresenter: effectiveRedActionPresenter
        )
        self.dualTargetCdpBridge = cdpBridge
        self.aiReaderController = AiReaderResearchController(bridge: cdpBridge)
        self.liveActionCoordinator = LiveActionAgentCoordinator(
            coreService: coreService,
            cdpBridge: cdpBridge,
            overlayView: liveActionOverlayView
        )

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
        configureSprint3Integrations()
        configureWebContainerCallbacks()
        subscribeToBroadcastNotifications()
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
        // Mount pass-through (`hitTest -> nil`) Live Action cursor/HUD overlay directly above content.
        rootVisualEffect.addSubview(liveActionOverlayView)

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

            liveActionOverlayView.leadingAnchor.constraint(equalTo: webContentContainer.leadingAnchor),
            liveActionOverlayView.trailingAnchor.constraint(equalTo: webContentContainer.trailingAnchor),
            liveActionOverlayView.topAnchor.constraint(equalTo: webContentContainer.topAnchor),
            liveActionOverlayView.bottomAnchor.constraint(equalTo: webContentContainer.bottomAnchor),
        ])
    }

    private func configureSprint3Integrations() {
        // 1. Mount 44px Native Side Panel Rail into the right slot (`0 / 6 / 44 / 44 + panelWidth`).
        attachSidePanelSlot(sidePanelController)
        sidePanelController.onEmergencyCancelAgent = { [weak self] in
            _ = self?.triggerEmergencyAgentCancel()
        }

        // 2. Wire `DualTargetCdpBridge` across `TabManager` (main tabs) + `SidePanelController` (`@sidepanel`).
        let provider = ClosureDualTargetHostProvider(
            activeMainTab: { [weak self] in
                guard let self, let tab = self.tabManager.activeTab else { return nil }
                return DualTargetHostSnapshot(
                    targetID: tab.targetID,
                    kind: .mainTab,
                    url: tab.url,
                    title: tab.title,
                    isActive: true,
                    aiReadEnabled: true,
                    isTornDown: tab.isTornDown
                )
            },
            sidePanel: { [weak self] in
                guard let self, self.sidePanelController.hasLiveWebContents else { return nil }
                return DualTargetHostSnapshot(
                    targetID: DualTargetConstants.sidePanelTargetID,
                    kind: .sidePanel,
                    url: self.sidePanelController.currentUrl ?? AddressBarInputResolver.blankURL,
                    title: self.sidePanelController.currentTitle,
                    isActive: self.sidePanelController.isVisible,
                    aiReadEnabled: self.sidePanelController.isAiReadEnabled,
                    isTornDown: !self.sidePanelController.hasLiveWebContents
                )
            },
            allMainTabs: { [weak self] in
                guard let self else { return [] }
                let selectedID = self.tabManager.selectedTabID
                return self.tabManager.tabs.map { tab in
                    DualTargetHostSnapshot(
                        targetID: tab.targetID,
                        kind: .mainTab,
                        url: tab.url,
                        title: tab.title,
                        isActive: tab.id == selectedID,
                        aiReadEnabled: true,
                        isTornDown: tab.isTornDown
                    )
                }
            },
            cefHostHandle: { [weak self] targetID in
                guard let self else { return nil }
                if targetID == DualTargetConstants.sidePanelTargetID {
                    return self.sidePanelController.cefHostHandle
                }
                if targetID == DualTargetConstants.activeTabTargetID {
                    return self.tabManager.activeTab?.cefHost
                }
                if let tab = self.tabManager.tab(withTargetID: targetID) {
                    return tab.cefHost
                }
                return nil
            },
            activateTarget: { [weak self] targetID in
                guard let self else { return false }
                if targetID == DualTargetConstants.sidePanelTargetID {
                    guard self.sidePanelController.hasLiveWebContents else { return false }
                    self.sidePanelController.revealForCitation(excerpt: nil, animated: false)
                    return true
                }
                if targetID == DualTargetConstants.activeTabTargetID {
                    return self.tabManager.activeTab != nil
                }
                if let tab = self.tabManager.tab(withTargetID: targetID) {
                    return self.tabManager.selectTab(id: tab.id) != nil
                }
                return false
            },
            readerMarkdownFallback: { [weak self] targetID in
                self?.readerMarkdownFallbackProvider?(targetID)
            },
            onHighlightApplied: { [weak self] targetID, event in
                guard let self else { return false }
                if targetID == DualTargetConstants.sidePanelTargetID {
                    self.sidePanelController.revealForCitation(excerpt: event.excerpt, animated: false)
                    return true
                }
                if let tab = self.tabManager.tab(withTargetID: targetID) {
                    _ = self.tabManager.selectTab(id: tab.id)
                }
                self.lastMainTabHighlightEvent = event
                return true
            }
        )
        dualTargetHostProvider = provider
        dualTargetCdpBridge.hostProvider = provider
    }

    private func configureWebContainerCallbacks() {
        webContentContainer.onSwipeBack = { [weak self] in
            self?.tabManager.goBackActiveTab()
        }
        webContentContainer.onSwipeForward = { [weak self] in
            self?.tabManager.goForwardActiveTab()
        }
        webContentContainer.onEmergencyCancelAgent = { [weak self] in
            _ = self?.triggerEmergencyAgentCancel()
        }
    }

    private func subscribeToBroadcastNotifications() {
        let securityToken = notificationCenter.addObserver(
            forName: SecurityPolicyBroadcast.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshGuardRelaxedBadge(animated: true)
            }
        }
        observerBox.add(securityToken)

        let hibernationToken = notificationCenter.addObserver(
            forName: TabHibernationCoordinator.configurationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let isEnabled = notification.userInfo?[TabHibernationCoordinator.enabledUserInfoKey] as? Bool
            let idleTimeout = notification.userInfo?[TabHibernationCoordinator.idleTimeoutSecondsUserInfoKey] as? TimeInterval
            MainActor.assumeIsolated {
                guard let self else { return }
                var updated = self.tabManager.hibernationCoordinator.configuration
                if let isEnabled {
                    updated.isEnabled = isEnabled
                }
                if let idleTimeout {
                    updated.idleTimeoutSeconds = idleTimeout
                }
                self.tabManager.hibernationCoordinator.updateConfiguration(updated)
            }
        }
        observerBox.add(hibernationToken)
    }

    /// Synchronizes the orange-red `GUARD RELAXED` toolbar badge directly against Rust `PrismCoreService`.
    public func refreshGuardRelaxedBadge(animated: Bool = true) {
        let relaxed = coreService.isGuardRelaxed()
        toolbarView.setGuardRelaxedVisible(relaxed, animated: animated)
    }

    /// Immediately aborts any active Live Action loop and Rust agent run (< 100ms hardware Esc takeover).
    @discardableResult
    public func triggerEmergencyAgentCancel() -> HardwareEscTakeoverMetrics {
        let metrics = liveActionCoordinator.triggerHardwareEscTakeover()
        coreService.cancelActiveAgent()
        return metrics
    }

    /// Forwards an `NSEvent` key press to the hardware Esc takeover handler.
    @discardableResult
    public func handleKeyEventForAgentTakeover(_ event: NSEvent) -> Bool {
        liveActionCoordinator.handleKeyEvent(event)
    }

    /// Propagates HTML5 video (e.g. YouTube player) full-screen transitions to auto-hide the Side Panel Rail.
    public func setVideoFullScreen(_ isFullScreen: Bool, animated: Bool = true) {
        sidePanelController.setVideoFullScreen(isFullScreen, animated: animated)
    }

    /// Sprint 3 clean extension hook for attaching the 44px Native Side Panel Rail.
    public func attachSidePanelSlot(_ provider: SidePanelSlotProviding?) {
        webContentContainer.attachSidePanelSlot(provider)
    }

    /// Attaches the unforgeable native AppKit Red-Action `NSPanel` presenter to this window's
    /// `DualTargetCdpBridge` so MainTab fallback actions are protected identically to Rust routes.
    public func setRedActionPresenter(_ presenter: (any RedActionConfirmationPresenting)?) {
        dualTargetCdpBridge.setRedActionPresenter(presenter)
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

    public func toggleAiResearchPopover(relativeTo anchorView: NSView? = nil) {
        if let existing = aiResearchPopover, existing.isShown {
            existing.performClose(nil)
            return
        }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = NSHostingController(
            rootView: AiResearchPopoverView(controller: aiReaderController)
        )
        aiResearchPopover = popover

        let targetAnchor = anchorView ?? toolbarView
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

        observerBox.removeAll()

        _ = liveActionCoordinator.triggerHardwareEscTakeover()

        shieldsPopover?.close()
        shieldsPopover = nil
        shieldsPopoverViewModel = nil

        aiResearchPopover?.close()
        aiResearchPopover = nil

        if let sideHandle = sidePanelController.cefHostHandle {
            dualTargetCdpBridge.detachHost(sideHandle)
        }
        sidePanelController.teardown()

        for tab in tabManager.tabs {
            if let handle = tab.cefHost {
                dualTargetCdpBridge.detachHost(handle)
            }
        }
        tabManager.teardownAllTabs()
        dualTargetCdpBridge.hostProvider = nil
        dualTargetHostProvider = nil

        delegate?.browserWindowControllerWillClose(self)
    }

    // MARK: - NSWindowDelegate (Including macOS Full-Screen Auto-Hide Linkage)

    public func windowDidBecomeKey(_ notification: Notification) {
        refreshGuardRelaxedBadge(animated: false)
    }

    public func windowWillEnterFullScreen(_ notification: Notification) {
        sidePanelController.setWindowFullScreen(true, animated: true)
    }

    public func windowDidExitFullScreen(_ notification: Notification) {
        sidePanelController.setWindowFullScreen(false, animated: true)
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
        _ = triggerEmergencyAgentCancel()
    }

    public override func cancelOperation(_ sender: Any?) {
        _ = triggerEmergencyAgentCancel()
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
            if let hostView = tab.hostView {
                webContentContainer.mountView(hostView, forTabID: tab.id, makeActive: true)
            } else {
                webContentContainer.showTab(tab.id)
            }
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

    public func tabManager(_ manager: TabManager, didHibernateTab tab: TabItem, record: HibernatedTabRecord) {
        webContentContainer.unmountTab(tab.id)
        tabStripView.updateTab(manager.snapshot(for: tab), animated: false)
    }

    public func tabManager(_ manager: TabManager, didWakeTab tab: TabItem, result: HibernationWakeResult) {
        if let hostView = tab.hostView {
            webContentContainer.mountView(
                hostView,
                forTabID: tab.id,
                makeActive: manager.selectedTabID == tab.id
            )
        }
        tabStripView.updateTab(manager.snapshot(for: tab), animated: false)
        if manager.selectedTabID == tab.id {
            window?.title = tab.title
            syncToolbarWithActiveTab()
        }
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
        _ = triggerEmergencyAgentCancel()
    }
}
