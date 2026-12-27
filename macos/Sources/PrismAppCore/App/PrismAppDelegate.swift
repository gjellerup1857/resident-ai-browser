import AppKit
import CefBridge
import Foundation
import PrismCoreService
import PrismSecurity

/// Pure native AppKit application delegate orchestrating CEF runtime lifecycle,
/// Rust `PrismCoreService`, unforgeable Red-Action `NSPanel` protection,
/// menu bar shortcuts, and multi-window management.
@MainActor
public final class PrismAppDelegate: NSObject, NSApplicationDelegate, BrowserMenuActions {
    public let coreService: PrismCoreService
    public let redActionPresenter: RedActionConfirmationPresenter
    public let windowManager: WindowManager
    public private(set) var coldStartDurationMs: Double = 0

    public init(
        coreService: PrismCoreService = PrismCoreService(),
        keychainStore: PrismKeychainStore = .system(),
        authGate: LocalAuthGate = .live,
        redActionPresenter: RedActionConfirmationPresenter = RedActionConfirmationPresenter()
    ) {
        self.coreService = coreService
        self.redActionPresenter = redActionPresenter
        // Immediately register the unforgeable native AppKit Red-Action NSPanel handler so every
        // Red-tier browser action and cross-pane taint transfer is protected from app launch,
        // including secondary browser windows opened via Cmd+N (`WindowManager`).
        self.redActionPresenter.attach(to: coreService)
        BrowserWindowController.registerRedActionPresenter(redActionPresenter, for: coreService)
        self.windowManager = WindowManager(
            coreService: coreService,
            keychainStore: keychainStore,
            authGate: authGate
        )
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        let startNanos = DispatchTime.now().uptimeNanoseconds

        redActionPresenter.attach(to: coreService)
        _ = prism_cef_runtime_initialize(nil)
        NSApp.mainMenu = BrowserMenuBuilder.makeMainMenu()
        let controller = windowManager.openNewWindow(
            initialURL: AddressBarInputResolver.defaultHomeURL,
            show: true
        )
        controller.setRedActionPresenter(redActionPresenter)
        NSApp.activate(ignoringOtherApps: true)

        let endNanos = DispatchTime.now().uptimeNanoseconds
        coldStartDurationMs = Double(endNanos - startNanos) / 1_000_000.0
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            let controller = windowManager.openNewWindow(
                initialURL: AddressBarInputResolver.defaultHomeURL,
                show: true
            )
            controller.setRedActionPresenter(redActionPresenter)
        }
        return true
    }

    public func applicationWillTerminate(_ notification: Notification) {
        windowManager.closeAllWindows()
        prism_cef_runtime_shutdown()
    }

    // MARK: - App-level Fallback Menu Actions (when zero browser windows are open)

    @objc public func prismNewWindow(_ sender: Any?) {
        let controller = windowManager.openNewWindow(
            initialURL: AddressBarInputResolver.defaultHomeURL,
            show: true
        )
        controller.setRedActionPresenter(redActionPresenter)
    }

    @objc public func prismOpenSettings(_ sender: Any?) {
        _ = windowManager.openSettings(selecting: nil, show: true)
    }

    @objc public func prismEmergencyCancelAgent(_ sender: Any?) {
        for controller in windowManager.windowControllers {
            _ = controller.triggerEmergencyAgentCancel()
        }
        coreService.cancelActiveAgent()
    }
}
