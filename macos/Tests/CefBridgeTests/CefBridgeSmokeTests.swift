import AppKit
import CefBridge
import Foundation
import Testing

@Suite("CefBridge Smoke & Live CEF Backend Tests")
struct CefBridgeSmokeTests {
    @Test("Bridge ABI version and live CEF 156 backend metadata")
    func bridgeAbiAndBackendMetadata() {
        #expect(prism_cef_bridge_abi_version() == 1)
        // With prebuilt CEF 156 + libcef_dll_wrapper.a linked (PRISM_HAS_CEF=1),
        // CefBridge must report `.liveCef` / `"live-cef"` accurately.
        #expect(prism_cef_has_live_cef() == true)
        #expect(prism_cef_runtime_backend_kind() == .liveCef)
        #expect(String(cString: prism_cef_runtime_backend_name()) == "live-cef")
    }

    @MainActor
    @Test("Host NSView is pure native AppKit (liveCef) and never spoofs WKWebView")
    func hostViewIsNativeAppKitNotWebView() throws {
        var config = PrismCefHostConfig(
            target_kind: .mainTab,
            target_id: nil,
            initial_url: nil,
            width: 1280,
            height: 800
        )
        let handle = "smoke-tab".withCString { tid in
            "https://example.com".withCString { url in
                config.target_id = tid
                config.initial_url = url
                return prism_cef_host_create(config)
            }
        }
        let unwrapped = try #require(handle)
        defer { prism_cef_host_destroy(unwrapped) }

        let view = try #require(prism_cef_host_get_view(unwrapped))
        let hostView = try #require(view as? PrismCefHostView)
        #expect(hostView.targetId == "smoke-tab")
        #expect(hostView.targetKind == .mainTab)
        #expect(hostView.backendKind == .liveCef)
        #expect(hostView.displayedURL == "https://example.com")

        // Verify class hierarchy never inherits from WebKit/WKWebView.
        var cls: AnyClass? = type(of: view)
        while let current = cls {
            let className = NSStringFromClass(current)
            #expect(!className.contains("WKWebView"))
            #expect(!className.contains("WebView"))
            cls = class_getSuperclass(current)
        }
    }
}
