import AppKit
import CefBridge
import Foundation
import PrismCoreService
import PrismSecurity

/// Pure native AppKit application delegate orchestrating CEF runtime lifecycle,
/// Rust `PrismCoreService`, menu bar shortcuts, and multi-window management.
@MainActor
public final class PrismAppDelegate: NSObject, NSApplicationDelegate, BrowserMenuActions {
    public let coreService: PrismCoreService
    public let windowManager: WindowManager
    public private(set) var coldStartDurationMs: Double = 0

    public init(
        coreService: PrismCoreService = PrismCoreService(),
        keychainStore: PrismKeychainStore = .system(),
        authGate: LocalAuthGate = .live
    ) {
        self.coreService = coreService
        self.windowManager = WindowManager(
            coreService: coreService,
            keychainStore: keychainStore,
            authGate: authGate
        )
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        let startNanos = DispatchTime.now().uptimeNanoseconds

        _ = prism_cef_runtime_initialize(nil)
        NSApp.mainMenu = BrowserMenuBuilder.makeMainMenu()
        _ = windowManager.openNewWindow(initialURL: AddressBarInputResolver.defaultHomeURL, show: true)
        NSApp.activate(ignoringOtherApps: true)

        let endNanos = DispatchTime.now().uptimeNanoseconds
        coldStartDurationMs = Double(endNanos - startNanos) / 1_000_000.0
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            _ = windowManager.openNewWindow(initialURL: AddressBarInputResolver.defaultHomeURL, show: true)
        }
        return true
    }

    public func applicationWillTerminate(_ notification: Notification) {
        windowManager.closeAllWindows()
        prism_cef_runtime_shutdown()
    }

    // MARK: - App-level Fallback Menu Actions (when zero browser windows are open)

    @objc public func prismNewWindow(_ sender: Any?) {
        _ = windowManager.openNewWindow(initialURL: AddressBarInputResolver.defaultHomeURL, show: true)
    }

    @objc public func prismOpenSettings(_ sender: Any?) {
        _ = windowManager.openSettings(selecting: nil, show: true)
    }

    @objc public func prismEmergencyCancelAgent(_ sender: Any?) {
        coreService.cancelActiveAgent()
    }
}
