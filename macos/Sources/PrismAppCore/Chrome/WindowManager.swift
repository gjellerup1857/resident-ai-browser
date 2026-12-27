import AppKit
import PrismCoreService
import PrismSecurity

/// Manages isolated multi-window browser lifecycles, lazy Settings window presentation,
/// and automatic security guard reversion when browser windows close.
@MainActor
public final class WindowManager: BrowserWindowControllerDelegate {
    public let coreService: PrismCoreService
    public let keychainStore: PrismKeychainStore
    public let authGate: LocalAuthGate
    public let notificationCenter: NotificationCenter

    public private(set) var windowControllers: [BrowserWindowController] = []
    private var settingsWindowController: SettingsWindowController?
    private let preferencesStore: UserDefaults?

    public var windowCount: Int {
        windowControllers.count
    }

    public init(
        coreService: PrismCoreService,
        keychainStore: PrismKeychainStore = .system(),
        authGate: LocalAuthGate = .live,
        preferencesStore: UserDefaults? = .standard,
        notificationCenter: NotificationCenter = .default
    ) {
        self.coreService = coreService
        self.keychainStore = keychainStore
        self.authGate = authGate
        self.preferencesStore = preferencesStore
        self.notificationCenter = notificationCenter
    }

    @discardableResult
    public func openNewWindow(
        initialURL: String = AddressBarInputResolver.defaultHomeURL,
        show: Bool = true
    ) -> BrowserWindowController {
        let controller = BrowserWindowController(
            coreService: coreService,
            initialURL: initialURL,
            notificationCenter: notificationCenter
        )
        controller.delegate = self

        // Offset cascaded new windows slightly so multiple windows do not overlap identically.
        if let previousFrame = windowControllers.last?.window?.frame, let newWindow = controller.window {
            let cascadedOrigin = NSPoint(x: previousFrame.origin.x + 24, y: previousFrame.origin.y - 24)
            newWindow.setFrameOrigin(cascadedOrigin)
        }

        windowControllers.append(controller)
        if show {
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
        }
        return controller
    }

    /// Lazily constructs and presents the native Settings window (`Cmd+,`), keeping cold start fast.
    @discardableResult
    public func openSettings(selecting tab: SettingsTab? = nil, show: Bool = true) -> SettingsWindowController {
        let controller: SettingsWindowController
        if let existing = settingsWindowController {
            controller = existing
        } else {
            let viewModel = SettingsViewModel(
                coreService: coreService,
                keychainStore: keychainStore,
                authGate: authGate,
                preferencesStore: preferencesStore,
                notificationCenter: notificationCenter
            )
            controller = SettingsWindowController(viewModel: viewModel)
            settingsWindowController = controller
        }

        if show {
            controller.present(selecting: tab)
        } else if let tab {
            controller.viewModel.selectedTab = tab
        }
        return controller
    }

    public func refreshAllGuardBadges(animated: Bool = false) {
        for controller in windowControllers {
            controller.refreshGuardRelaxedBadge(animated: animated)
        }
    }

    public func closeAllWindows() {
        let current = windowControllers
        for controller in current {
            controller.window?.close()
            controller.performCleanupOnClose()
        }
    }

    // MARK: - BrowserWindowControllerDelegate

    public func browserWindowControllerDidRequestNewWindow(_ controller: BrowserWindowController) {
        openNewWindow(initialURL: AddressBarInputResolver.defaultHomeURL, show: true)
    }

    public func browserWindowController(
        _ controller: BrowserWindowController,
        didRequestSettingsTab tab: SettingsTab?
    ) {
        openSettings(selecting: tab, show: true)
    }

    public func browserWindowControllerWillClose(_ controller: BrowserWindowController) {
        windowControllers.removeAll { $0.windowID == controller.windowID }
        // Trigger auto-revert safeguard if relaxed policy has `autoRevertOnWindowClose == true`.
        let reverted = coreService.handleWindowClosed()
        if reverted {
            settingsWindowController?.viewModel.refreshSecurityPolicy()
            SecurityPolicyBroadcast.postDidChange(center: notificationCenter)
            refreshAllGuardBadges(animated: true)
        }
    }
}
