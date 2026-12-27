import AppKit
import CefBridge
import PrismCoreBindings
import PrismCoreService
import PrismSecurity

/// Public launch entry for the native macOS `PrismApp` executable target.
public enum PrismAppCoreEntry {
    public static func abiVersion() -> UInt32 {
        prism_cef_bridge_abi_version()
    }

    public static func cefBackendName() -> String {
        String(cString: prism_cef_runtime_backend_name())
    }

    @MainActor
    public static func runApplication() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)

        let delegate = PrismAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
