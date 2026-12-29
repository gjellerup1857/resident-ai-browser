import AppKit
import CefBridge
import Foundation
@testable import PrismAppCore
import PrismCoreService
import Testing

@Suite("Extension Reliability Regressions (Install Status, Anti-Reload, Popup & SidePanel)", .serialized)
struct ExtensionReliabilityRegressionTests {
    // MARK: 1. Versioned Managed Path Extension ID Extraction

    @Test("prism_cef_extract_extension_id_from_path extracts 32-char ID from managed <id>/<version> paths")
    func extractExtensionIDFromVersionedManagedPath() {
        func extract(_ path: String) -> String {
            var buf = [CChar](repeating: 0, count: 128)
            let written = path.withCString { ptr in
                prism_cef_extract_extension_id_from_path(ptr, &buf, buf.count)
            }
            guard written > 0 else { return "" }
            return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        }

        let bitwardenPath = "/Users/user/Library/Application Support/ProjectPrism/Extensions/nngceckbapebfimnlniiiahkandclblb/2026.11.2"
        let musePath = "/Users/user/Library/Application Support/ProjectPrism/Extensions/jnakhhjmpmoohbjgfccbccfoifnmbdjd/2.1.125/"
        let directIDPath = "/tmp/extensions/jnakhhjmpmoohbjgfccbccfoifnmbdjd"
        let unpackedPath = "/Users/user/dev/my-custom-extension"

        #expect(extract(bitwardenPath) == "nngceckbapebfimnlniiiahkandclblb")
        #expect(extract(musePath) == "jnakhhjmpmoohbjgfccbccfoifnmbdjd")
        #expect(extract(directIDPath) == "jnakhhjmpmoohbjgfccbccfoifnmbdjd")
        #expect(extract(unpackedPath) == "my-custom-extension")
    }

    // MARK: 2. Content Script Shim Idempotency & Safe runtime.connect

    @Test("Content script wrapper includes per-page idempotency guard and safe chrome.runtime.connect shim")
    func contentScriptWrapperIncludesConnectShimAndIdempotencyGuard() {
        let config = PrismCefHostConfig(
            target_kind: .mainTab,
            target_id: nil,
            initial_url: nil,
            width: 1024,
            height: 768
        )
        guard let host = prism_cef_host_create(config) else {
            Issue.record("Failed to create PrismCefHostHandle")
            return
        }
        defer { prism_cef_host_destroy(host) }

        let extID = strdup("nngceckbapebfimnlniiiahkandclblb")!
        let extName = strdup("Bitwarden")!
        let extVer = strdup("2026.11.2")!
        let matches = strdup("https://example.com/*")!
        let js = strdup("const p = chrome.runtime.connect({name:'test'}); p.disconnect();")!
        defer {
            free(extID)
            free(extName)
            free(extVer)
            free(matches)
            free(js)
            prism_cef_clear_extension_content_scripts()
        }

        var rule = PrismCefExtensionContentScriptRule(
            extension_id: UnsafePointer(extID),
            extension_name: UnsafePointer(extName),
            extension_version: UnsafePointer(extVer),
            matches_newline_separated: UnsafePointer(matches),
            exclude_matches_newline_separated: nil,
            css_utf8: nil,
            js_utf8: UnsafePointer(js),
            run_at: .documentStart,
            enabled: true
        )
        let registered = withUnsafePointer(to: &rule) { ptr in
            prism_cef_set_extension_content_scripts(ptr, 1)
        }
        #expect(registered == 1)

        let applied = "https://example.com/login".withCString { urlPtr in
            prism_cef_host_apply_extension_content_scripts(host, urlPtr, .documentStart)
        }
        #expect(applied == 1)

        var jsBuf = [CChar](repeating: 0, count: 16_384)
        let jsLen = prism_cef_host_copy_last_user_script(host, &jsBuf, jsBuf.count)
        #expect(jsLen > 0)
        let injectedJS = jsBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        #expect(injectedJS.contains("__prismInjectedExtScripts"))
        #expect(injectedJS.contains("connect:function(info)"))
        #expect(injectedJS.contains("__prismNoopPort"))
    }

    // MARK: 3. MV3 side_panel.default_path Parsing & Legacy Registry Backfill

    @Test("ChromeExtensionManager parses side_panel.default_path and backfills legacy registry.json on launch")
    @MainActor
    func sidePanelDefaultPathParsedAndBackfilledFromDiskManifest() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("prism-ext-sidepanel-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let museID = "jnakhhjmpmoohbjgfccbccfoifnmbdjd"
        let museDir = tempRoot
            .appendingPathComponent(museID, isDirectory: true)
            .appendingPathComponent("2.1.125", isDirectory: true)
        let panelDir = museDir.appendingPathComponent("panel", isDirectory: true)
        try fm.createDirectory(at: panelDir, withIntermediateDirectories: true)
        try "<!doctype html><html><body>Muse Panel</body></html>"
            .write(to: panelDir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)

        let manifestJSON = """
        {
          "manifest_version": 3,
          "name": "Muse from Meta",
          "version": "2.1.125",
          "description": "Personal AI assistant",
          "key": "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAtest",
          "background": { "service_worker": "background.js" },
          "action": { "default_icon": { "16": "icon16.png" } },
          "side_panel": { "default_path": "panel/index.html" }
        }
        """
        try manifestJSON.write(
            to: museDir.appendingPathComponent("manifest.json"),
            atomically: true,
            encoding: .utf8
        )

        // Write a legacy registry.json record missing `sidePanelPath` and `hasBackgroundService: false`.
        let legacyRegistryJSON = """
        [
          {
            "id": "\(museID)",
            "name": "Muse from Meta",
            "version": "2.1.125",
            "description": "Personal AI assistant",
            "installPath": "\(museDir.path)",
            "manifestVersion": 3,
            "isEnabled": true,
            "contentScripts": [],
            "permissions": ["sidePanel", "tabs"],
            "sourceStoreURL": "https://chromewebstore.google.com/detail/muse-from-meta/\(museID)",
            "installedAt": "2026-12-29T07:50:20Z",
            "isUnpacked": false,
            "isPinnedToToolbar": true,
            "hasBackgroundService": false
          }
        ]
        """
        try legacyRegistryJSON.write(
            to: tempRoot.appendingPathComponent("registry.json"),
            atomically: true,
            encoding: .utf8
        )

        let manager = ChromeExtensionManager(storageDirectoryURL: tempRoot)
        let loaded = try #require(manager.extensionRecord(forID: museID))
        #expect(loaded.popupPath == nil)
        #expect(loaded.sidePanelPath == "panel/index.html")
        #expect(loaded.effectivePopupPath == "panel/index.html")
        #expect(loaded.hasInteractiveSurface == true)
        #expect(loaded.hasBackgroundService == true)
        #expect(loaded.sidePanelFileURL?.lastPathComponent == "index.html")
        #expect(loaded.isPinnedToToolbar == true)
        #expect(manager.requiresRestartToActivate(loaded) == true)

        // Ensure backfilled metadata was persisted back to registry.json.
        let reloadedRegistryText = try String(contentsOf: tempRoot.appendingPathComponent("registry.json"), encoding: .utf8)
        #expect(reloadedRegistryText.contains("\"sidePanelPath\""))
        #expect(reloadedRegistryText.contains("panel\\/index.html") || reloadedRegistryText.contains("panel/index.html"))
    }

    // MARK: 4. Chrome Web Store Installed Status Synchronization & Banner Suppression

    @Test("syncChromeWebStoreUI injects live installed status map, remove/relaunch handlers, and Switch-to-Chrome banner hiding")
    @MainActor
    func chromeWebStoreSyncInjectsLiveInstalledStateWithoutReload() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("prism-cws-sync-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let museID = "jnakhhjmpmoohbjgfccbccfoifnmbdjd"
        let museDir = tempRoot
            .appendingPathComponent(museID, isDirectory: true)
            .appendingPathComponent("2.1.125", isDirectory: true)
        try fm.createDirectory(at: museDir, withIntermediateDirectories: true)
        let manifestJSON = """
        {
          "manifest_version": 3,
          "name": "Muse from Meta",
          "version": "2.1.125",
          "key": "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAtest",
          "side_panel": { "default_path": "panel/index.html" }
        }
        """
        try manifestJSON.write(
            to: museDir.appendingPathComponent("manifest.json"),
            atomically: true,
            encoding: .utf8
        )

        let registryJSON = """
        [
          {
            "id": "\(museID)",
            "name": "Muse from Meta",
            "version": "2.1.125",
            "description": "",
            "installPath": "\(museDir.path)",
            "manifestVersion": 3,
            "isEnabled": true,
            "contentScripts": [],
            "sidePanelPath": "panel/index.html",
            "permissions": [],
            "installedAt": "2026-12-29T07:50:20Z",
            "isUnpacked": false,
            "isPinnedToToolbar": true,
            "hasBackgroundService": true
          }
        ]
        """
        try registryJSON.write(
            to: tempRoot.appendingPathComponent("registry.json"),
            atomically: true,
            encoding: .utf8
        )

        let manager = ChromeExtensionManager(storageDirectoryURL: tempRoot)
        let stateJSON = manager.serializedInstalledExtensionsStateJSON()
        #expect(stateJSON.contains(museID))
        #expect(stateJSON.contains("\"installed\":true"))
        #expect(stateJSON.contains("\"requires_restart\":true"))

        let storeURL = "https://chromewebstore.google.com/detail/muse-from-meta/\(museID)"
        let host: OpaquePointer? = storeURL.withCString { urlPtr in
            let config = PrismCefHostConfig(
                target_kind: .mainTab,
                target_id: nil,
                initial_url: urlPtr,
                width: 1280,
                height: 800
            )
            return prism_cef_host_create(config)
        }
        guard let host else {
            Issue.record("Failed to create host for CWS sync test")
            return
        }
        defer { prism_cef_host_destroy(host) }

        let synced = manager.syncChromeWebStoreUI(on: host)
        #expect(synced == true)

        var jsBuf = [CChar](repeating: 0, count: 32_768)
        let jsLen = prism_cef_host_copy_last_user_script(host, &jsBuf, jsBuf.count)
        #expect(jsLen > 0)
        let script = jsBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }

        #expect(script.contains(museID))
        #expect(script.contains("isSwitchBannerText"))
        #expect(script.contains("從 Prism 移除"))
        #expect(script.contains("已安裝 · 重新啟動以啟用"))
        #expect(script.contains("cws_remove_request"))
        #expect(script.contains("cws_relaunch_request"))
        #expect(script.contains("pointerdown"))
        #expect(!script.contains("location.reload"))
    }

    // MARK: 5. Floating Popup Panel Level & Side Panel Surface Support

    @Test("Extension popup and toolbar floating panels use .floating level above Chrome tab child windows and support sidePanelPath")
    @MainActor
    func extensionPanelsFloatAboveMainWindowAndSupportSidePanelSurface() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("prism-popup-level-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let manager = ChromeExtensionManager(storageDirectoryURL: tempRoot)

        let hostWindow = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 1200, height: 800),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        let anchorButton = NSButton(frame: NSRect(x: 1060, y: 740, width: 26, height: 26))
        hostWindow.contentView?.addSubview(anchorButton)
        defer { hostWindow.orderOut(nil) }

        let museRecord = ChromeExtensionRecord(
            id: "jnakhhjmpmoohbjgfccbccfoifnmbdjd",
            name: "Muse from Meta",
            version: "2.1.125",
            description: "Side panel extension",
            installPath: tempRoot.path,
            manifestVersion: 3,
            isEnabled: true,
            popupPath: nil,
            sidePanelPath: "panel/index.html",
            isUnpacked: false,
            isPinnedToToolbar: true,
            hasBackgroundService: true
        )

        let popupController = ChromeExtensionPopupPanelController(manager: manager)
        defer { popupController.close() }

        popupController.present(for: museRecord, relativeTo: anchorButton)
        #expect(popupController.isShown == true)
        #expect(popupController.isShowingRestartPrompt == true)

        let popupPanel = try #require(popupController.panel)
        #expect(popupPanel.level == .floating)
        #expect(popupPanel.level.rawValue > hostWindow.level.rawValue)
        #expect(popupPanel.hidesOnDeactivate == false)

        // Clicking inside the popup panel must NOT dismiss it.
        let insidePoint = NSPoint(x: popupPanel.frame.midX, y: popupPanel.frame.midY)
        #expect(popupController.handleMouseDownAtScreenPoint(insidePoint) == false)
        #expect(popupController.isShown == true)

        // Clicking outside both panel and anchor button dismisses cleanly.
        let outsidePoint = NSPoint(x: popupPanel.frame.minX - 40, y: popupPanel.frame.midY)
        #expect(popupController.handleMouseDownAtScreenPoint(outsidePoint) == true)
        #expect(popupController.isShown == false)

        // Verify the toolbar Extensions floating menu panel also uses .floating level.
        let toolbarPopover = ChromeExtensionToolbarPopoverController(manager: manager)
        defer { toolbarPopover.close() }

        toolbarPopover.present(
            relativeTo: anchorButton,
            currentPageURL: "https://chromewebstore.google.com/detail/muse-from-meta/jnakhhjmpmoohbjgfccbccfoifnmbdjd",
            currentPageTitle: "Muse from Meta - Chrome 線上應用程式商店",
            actions: ChromeExtensionToolbarActions()
        )
        let menuPanel = try #require(toolbarPopover.panel)
        #expect(menuPanel.level == .floating)
        #expect(menuPanel.hidesOnDeactivate == false)
    }

    // MARK: 6. SuppressedChromeWindowRouter Deduplication Against Duplicate CWS Tabs

    @Test("SuppressedChromeWindowRouter focuses existing tab instead of spawning duplicate Chrome Web Store tabs")
    @MainActor
    func suppressedWindowRouterDeduplicatesChromeWebStoreTabs() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("prism-router-dedupe-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let suiteName = "com.projectprism.tests.router.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let museURL = "https://chromewebstore.google.com/detail/muse-from-meta/jnakhhjmpmoohbjgfccbccfoifnmbdjd"
        let altSlugMuseURL = "https://chromewebstore.google.com/detail/jnakhhjmpmoohbjgfccbccfoifnmbdjd"

        _ = NSApplication.shared
        let extManager = ChromeExtensionManager(storageDirectoryURL: tempRoot)
        let coreService = PrismCoreService(dataDir: ":memory:")
        let controller = BrowserWindowController(
            coreService: coreService,
            initialURL: museURL,
            preferencesStore: defaults,
            bookmarkHistoryStore: BookmarkHistoryStore(
                storageURL: tempRoot.appendingPathComponent("bookmarks.json")
            ),
            isIncognito: false,
            extensionManager: extManager
        )
        controller.window?.isReleasedWhenClosed = false
        SuppressedChromeWindowRouter.shared.resetDeduplicationStateForTesting()
        SuppressedChromeWindowRouter.shared.register(controller)
        defer {
            SuppressedChromeWindowRouter.shared.unregister(controller)
            SuppressedChromeWindowRouter.shared.resetDeduplicationStateForTesting()
            controller.window?.orderOut(nil as Any?)
            controller.close()
        }

        let initialTabCount = controller.tabManager.tabs.count
        #expect(initialTabCount == 1)

        // Routing the same CWS URL or an alternate slug for the same extension ID must NOT open a duplicate tab.
        let routedSame = SuppressedChromeWindowRouter.shared.routeSuppressedURL(museURL)
        let routedAltSlug = SuppressedChromeWindowRouter.shared.routeSuppressedURL(altSlugMuseURL)
        #expect(routedSame == true)
        #expect(routedAltSlug == true)
        #expect(controller.tabManager.tabs.count == initialTabCount)

        // Routing a distinct external URL opens exactly one new tab, and immediate duplicates are suppressed.
        let t0 = Date()
        let openedOnce = SuppressedChromeWindowRouter.shared.routeSuppressedURL("https://muse.ai/welcome", now: t0)
        let openedDuplicate = SuppressedChromeWindowRouter.shared.routeSuppressedURL("https://muse.ai/welcome", now: t0.addingTimeInterval(0.4))
        #expect(openedOnce == true)
        #expect(openedDuplicate == true)
        #expect(controller.tabManager.tabs.count == initialTabCount + 1)
    }

    // MARK: 7. Managed Extension Popup Identifier Whitelisted by Unexpected Window Guard

    @Test("PrismAppDelegate whitelists com.projectprism.cef.managed-extension-popup window identifier")
    @MainActor
    func managedExtensionPopupWindowIdentifierIsWhitelisted() {
        final class MockBridgedContentView: NSView {}

        let popupWin = NSWindow(
            contentRect: NSRect(x: -3000, y: -3000, width: 380, height: 540),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        popupWin.isReleasedWhenClosed = false
        popupWin.contentView = MockBridgedContentView(frame: NSRect(x: 0, y: 0, width: 380, height: 540))
        popupWin.identifier = NSUserInterfaceItemIdentifier("com.projectprism.cef.managed-extension-popup")

        #expect(PrismAppDelegate.isUnexpectedChromiumWindow(popupWin) == false)
    }
}
