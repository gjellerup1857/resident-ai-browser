import AppKit
import PrismCoreService
import PrismSecurity
import SwiftUI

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
    private var sharedSettingsViewModel: SettingsViewModel?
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
            notificationCenter: notificationCenter,
            preferencesStore: preferencesStore,
            keychainStore: keychainStore,
            authGate: authGate,
            settingsViewModel: ensureSharedSettingsViewModel()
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

    /// Opens an isolated Private / Incognito browser window backed by in-memory `PrismCoreService`,
    /// in-memory `BookmarkHistoryStore`, and in-memory CEF `CefRequestContext` (`prism_cef_host_create_incognito`).
    @discardableResult
    public func openNewIncognitoWindow(
        initialURL: String = AddressBarInputResolver.defaultHomeURL,
        show: Bool = true
    ) -> BrowserWindowController {
        let incognitoCore = PrismCoreService(dataDir: ":memory:")
        let incognitoStore = BookmarkHistoryStore(storageURL: nil)
        let inheritedPresenter = BrowserWindowController.registeredRedActionPresenter(for: coreService)
        let controller = BrowserWindowController(
            coreService: incognitoCore,
            initialURL: initialURL,
            notificationCenter: notificationCenter,
            redActionPresenter: inheritedPresenter,
            preferencesStore: preferencesStore,
            bookmarkHistoryStore: incognitoStore,
            keychainStore: keychainStore,
            authGate: authGate,
            settingsViewModel: ensureSharedSettingsViewModel(),
            isIncognito: true
        )
        controller.delegate = self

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

    /// Lazily constructs and presents the standalone native Settings window (fallback when zero
    /// browser windows are open, and for direct settings window tests).
    @discardableResult
    public func openSettings(selecting tab: SettingsTab? = nil, show: Bool = true) -> SettingsWindowController {
        let controller: SettingsWindowController
        if let existing = settingsWindowController {
            controller = existing
        } else {
            let vm = ensureSharedSettingsViewModel()
            let slots = PrismSettingsIntegrationSlots.makeSlots(
                keychainStore: keychainStore,
                preferencesStore: preferencesStore,
                profileManager: .shared,
                extensionManager: .shared,
                settingsViewModel: vm,
                onOpenURL: { [weak self] url in
                    guard let self else { return }
                    if let active = self.windowControllers.first(where: { $0.window?.isKeyWindow == true })
                        ?? self.windowControllers.last
                    {
                        active.tabManager.createTab(url: url, select: true)
                        active.window?.makeKeyAndOrderFront(nil)
                    } else {
                        _ = self.openNewWindow(initialURL: url, show: true)
                    }
                },
                onOpenSettingsTab: { [weak self] targetTab in
                    self?.settingsWindowController?.viewModel.selectedTab = targetTab
                },
                onSwitchProfile: { [weak self] profile in
                    guard let self else { return }
                    for controller in self.windowControllers where !controller.isIncognito {
                        controller.switchActiveProfile(profile)
                    }
                },
                onOpenGuestWindow: { [weak self] in
                    _ = self?.openNewIncognitoWindow(initialURL: AddressBarInputResolver.defaultHomeURL, show: true)
                }
            )
            controller = SettingsWindowController(
                viewModel: vm,
                oraAISettingsContent: slots.oraAI,
                extensionsSettingsContent: slots.extensions,
                profilesManagementContent: slots.profiles
            )
            settingsWindowController = controller
        }

        if show {
            controller.present(selecting: tab)
        } else if let tab {
            controller.viewModel.selectedTab = tab
        }
        return controller
    }

    private func ensureSharedSettingsViewModel() -> SettingsViewModel {
        if let existing = sharedSettingsViewModel {
            return existing
        }
        let created = SettingsViewModel(
            coreService: coreService,
            keychainStore: keychainStore,
            authGate: authGate,
            preferencesStore: preferencesStore,
            notificationCenter: notificationCenter
        )
        created.onOpenChromeWebStore = { [weak self] in
            guard let self else { return }
            if let active = self.windowControllers.first(where: { $0.window?.isKeyWindow == true })
                ?? self.windowControllers.last
            {
                active.prismOpenExtensionStore(nil)
            } else {
                _ = self.openNewWindow(initialURL: ChromeExtensionManager.chromeWebStoreURLString, show: true)
            }
        }
        created.onOpenExtensionURL = { [weak self] url in
            guard let self else { return }
            if let active = self.windowControllers.first(where: { $0.window?.isKeyWindow == true })
                ?? self.windowControllers.last
            {
                active.tabManager.createTab(url: url, select: true)
                active.window?.makeKeyAndOrderFront(nil)
            } else {
                _ = self.openNewWindow(initialURL: url, show: true)
            }
        }
        created.onClearDownloadHistory = {
            DownloadManager.shared.clearCompletedDownloads()
        }
        let isPersistentCore = coreService.dataDirectoryPath != ":memory:" && !coreService.dataDirectoryPath.isEmpty
        if isPersistentCore {
            let activeProfile = BrowserProfileManager.shared.activeProfile
            created.syncActiveProfileAppearance(
                name: activeProfile.name,
                accentColorHex: activeProfile.avatarColorHex
            )
            created.onUpdateActiveProfileAppearance = { newName, newColorHex in
                let current = BrowserProfileManager.shared.activeProfile
                _ = try? BrowserProfileManager.shared.updateProfile(
                    id: current.id,
                    name: newName,
                    avatarColorHex: newColorHex
                )
            }
        }
        sharedSettingsViewModel = created
        return created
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

    public func browserWindowControllerDidRequestNewIncognitoWindow(_ controller: BrowserWindowController) {
        openNewIncognitoWindow(initialURL: AddressBarInputResolver.defaultHomeURL, show: true)
    }

    public func browserWindowController(
        _ controller: BrowserWindowController,
        didRequestMoveTabToNewWindow url: String,
        title: String,
        isAudioMuted: Bool
    ) -> BrowserWindowController? {
        let newWindow = controller.isIncognito
            ? openNewIncognitoWindow(initialURL: url, show: true)
            : openNewWindow(initialURL: url, show: true)
        if let transferredTab = newWindow.tabManager.activeTab {
            if !title.isEmpty && transferredTab.title != title {
                transferredTab.updateTitle(title)
            }
            if isAudioMuted {
                transferredTab.setAudioMuted(true)
            }
        }
        return newWindow
    }

    public func browserWindowController(
        _ controller: BrowserWindowController,
        didRequestOpenURLInProfileContainer url: String,
        profile: BrowserProfile
    ) -> BrowserWindowController? {
        let newWindow = openNewWindow(initialURL: url, show: true)
        newWindow.switchActiveProfile(profile)
        return newWindow
    }

    public func browserWindowController(
        _ controller: BrowserWindowController,
        didRequestSettingsTab tab: SettingsTab?
    ) {
        // Brave-style in-tab Settings is already opened inside `controller` via `openSettingsInTab`;
        // do not spawn a redundant standalone Settings window.
        if let existing = settingsWindowController, existing.window?.isVisible == true, let tab {
            existing.viewModel.selectedTab = tab
        }
    }

    public func browserWindowControllerWillClose(_ controller: BrowserWindowController) {
        windowControllers.removeAll { $0.windowID == controller.windowID }
        // Trigger auto-revert safeguard if relaxed policy has `autoRevertOnWindowClose == true`.
        let reverted = coreService.handleWindowClosed()
        if reverted {
            sharedSettingsViewModel?.refreshSecurityPolicy()
            sharedSettingsViewModel?.oraAIConfigStore.setRespectZeroAIDomains(true)
            settingsWindowController?.viewModel.refreshSecurityPolicy()
            SecurityPolicyBroadcast.postDidChange(center: notificationCenter)
            refreshAllGuardBadges(animated: true)
        }
    }
}
