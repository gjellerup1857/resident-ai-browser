import AppKit
import CefBridge
import Foundation
@testable import PrismAppCore
import PrismCoreService
import Testing

@objc(ChromeTestNativeWidgetMacNSWindow)
private final class ChromeTestNativeWidgetMacNSWindow: NSWindow {}

@objc(ChromeTestNativeWidgetMacOverlayNSWindow)
private final class ChromeTestNativeWidgetMacOverlayNSWindow: NSWindow {}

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

    // MARK: 8. Autofill / Select Child Popups Never Killed by Unexpected Window Guard

    @Test("PrismAppDelegate whitelists Chromium Autofill dropdowns & child overlays attached to managed tabs, OAuth popups, and extension popups")
    @MainActor
    func autofillDropdownChildWindowsOfManagedCefWindowsAreNeverSuppressed() {
        final class MockBridgedContentView: NSView {}

        func makeManagedParent(identifier: String) -> NSWindow {
            let win = NSWindow(
                contentRect: NSRect(x: -3500, y: -3500, width: 520, height: 660),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            win.isReleasedWhenClosed = false
            win.identifier = NSUserInterfaceItemIdentifier(identifier)
            return win
        }

        func makeAutofillDropdownChild() -> NSWindow {
            let child = ChromeTestNativeWidgetMacNSWindow(
                contentRect: NSRect(x: -3400, y: -3200, width: 320, height: 180),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            child.isReleasedWhenClosed = false
            child.contentView = MockBridgedContentView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
            return child
        }

        // 1. Autofill dropdown hosted over a managed OAuth popup (`accounts.google.com`).
        let oauthParent = makeManagedParent(identifier: "com.projectprism.cef.managed-oauth-popup")
        let oauthAutofillChild = makeAutofillDropdownChild()
        oauthParent.addChildWindow(oauthAutofillChild, ordered: .above)
        defer {
            oauthParent.removeChildWindow(oauthAutofillChild)
            oauthAutofillChild.orderOut(nil)
            oauthParent.orderOut(nil)
        }
        #expect(PrismAppDelegate.isUnexpectedChromiumWindow(oauthAutofillChild) == false)

        // 2. Autofill dropdown hosted over a managed Chrome main tab (2-level ancestor chain).
        let hostWin = NSWindow(
            contentRect: NSRect(x: -3600, y: -3600, width: 1200, height: 800),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        hostWin.isReleasedWhenClosed = false
        let tabChild = makeManagedParent(identifier: "com.projectprism.cef.managed-chrome-tab")
        let tabAutofillGrandchild = makeAutofillDropdownChild()
        hostWin.addChildWindow(tabChild, ordered: .above)
        tabChild.addChildWindow(tabAutofillGrandchild, ordered: .above)
        defer {
            tabChild.removeChildWindow(tabAutofillGrandchild)
            hostWin.removeChildWindow(tabChild)
            tabAutofillGrandchild.orderOut(nil)
            tabChild.orderOut(nil)
            hostWin.orderOut(nil)
        }
        #expect(
            PrismAppDelegate.isUnexpectedChromiumWindow(
                tabAutofillGrandchild,
                managedWindows: [ObjectIdentifier(hostWin)]
            ) == false
        )

        // 3. `<select>` / dropdown child hosted inside a managed extension popup panel.
        let extPopupParent = makeManagedParent(identifier: "com.projectprism.cef.managed-extension-popup")
        let extDropdownChild = makeAutofillDropdownChild()
        extPopupParent.addChildWindow(extDropdownChild, ordered: .above)
        defer {
            extPopupParent.removeChildWindow(extDropdownChild)
            extDropdownChild.orderOut(nil)
            extPopupParent.orderOut(nil)
        }
        #expect(PrismAppDelegate.isUnexpectedChromiumWindow(extDropdownChild) == false)

        // 4. Chromium `NativeWidgetMacOverlayNSWindow` transient overlay is never suppressed.
        let overlayWin = ChromeTestNativeWidgetMacOverlayNSWindow(
            contentRect: NSRect(x: -3300, y: -3300, width: 260, height: 140),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        overlayWin.isReleasedWhenClosed = false
        overlayWin.contentView = MockBridgedContentView(frame: NSRect(x: 0, y: 0, width: 260, height: 140))
        defer { overlayWin.orderOut(nil) }
        #expect(PrismAppDelegate.isUnexpectedChromiumWindow(overlayWin) == false)

        // 5. Genuine orphan top-level rogue Chromium window (no parent, no managed ID) MUST still be blocked.
        let rogueWin = ChromeTestNativeWidgetMacNSWindow(
            contentRect: NSRect(x: -3200, y: -3200, width: 800, height: 600),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        rogueWin.isReleasedWhenClosed = false
        rogueWin.contentView = MockBridgedContentView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        defer { rogueWin.orderOut(nil) }
        #expect(PrismAppDelegate.isUnexpectedChromiumWindow(rogueWin) == true)
    }

    // MARK: 9. Taller Extension Popup Geometry & Typography/Zoom Isolation

    @Test("Bitwarden & Muse extension popups use taller default/side-panel heights, clamp cleanly on compact screens, and stay isolated from webpage typography & zoom")
    @MainActor
    func extensionPopupTallerSizingAndTypographyZoomIsolation() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("prism-ext-size-iso-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let bitwardenRecord = ChromeExtensionRecord(
            id: "nngceckbapebfimnlniiiahkandclblb",
            name: "Bitwarden Password Manager",
            version: "2026.11.2",
            description: "Password manager",
            installPath: tempRoot.path,
            manifestVersion: 3,
            isEnabled: true,
            popupPath: "popup/index.html",
            sidePanelPath: "sidepanel-disabled.html",
            isUnpacked: false,
            isPinnedToToolbar: true,
            hasBackgroundService: true
        )
        let museRecord = ChromeExtensionRecord(
            id: "jnakhhjmpmoohbjgfccbccfoifnmbdjd",
            name: "Muse from Meta",
            version: "2.1.125",
            description: "Side panel AI assistant",
            installPath: tempRoot.path,
            manifestVersion: 3,
            isEnabled: true,
            popupPath: nil,
            sidePanelPath: "panel/index.html",
            isUnpacked: false,
            isPinnedToToolbar: true,
            hasBackgroundService: true
        )

        #expect(ChromeExtensionPopupPanelController.defaultPanelSize == NSSize(width: 400, height: 640))
        #expect(ChromeExtensionPopupPanelController.sidePanelPopupSize == NSSize(width: 420, height: 680))
        #expect(ChromeExtensionPopupPanelController.preferredPanelSize(for: bitwardenRecord) == NSSize(width: 400, height: 640))
        #expect(ChromeExtensionPopupPanelController.preferredPanelSize(for: museRecord) == NSSize(width: 420, height: 680))

        // Large screen retains full 640pt / 680pt height.
        let largeScreen = NSRect(x: 0, y: 0, width: 1728, height: 1080)
        let largeWindow = NSRect(x: 100, y: 120, width: 1300, height: 860)
        let toolbarAnchor = NSRect(x: 1260, y: 900, width: 26, height: 26)

        let bwFrame = ChromeExtensionPopupPanelController.computePanelFrame(
            anchorRectInScreen: toolbarAnchor,
            windowFrameInScreen: largeWindow,
            visibleScreenFrame: largeScreen,
            panelSize: ChromeExtensionPopupPanelController.preferredPanelSize(for: bitwardenRecord)
        )
        #expect(bwFrame.size == NSSize(width: 400, height: 640))
        #expect(bwFrame.minY >= largeScreen.minY + ChromeExtensionPopupPanelController.screenBottomMargin)

        let museFrame = ChromeExtensionPopupPanelController.computePanelFrame(
            anchorRectInScreen: toolbarAnchor,
            windowFrameInScreen: largeWindow,
            visibleScreenFrame: largeScreen,
            panelSize: ChromeExtensionPopupPanelController.preferredPanelSize(for: museRecord)
        )
        #expect(museFrame.size == NSSize(width: 420, height: 680))
        #expect(museFrame.minY >= largeScreen.minY + ChromeExtensionPopupPanelController.screenBottomMargin)

        // Compact screen safely clamps height so the panel never clips off screen.
        let compactScreen = NSRect(x: 0, y: 0, width: 1280, height: 620)
        let compactWindow = NSRect(x: 0, y: 0, width: 1280, height: 620)
        let compactAnchor = NSRect(x: 1180, y: 560, width: 26, height: 26)
        let clampedFrame = ChromeExtensionPopupPanelController.computePanelFrame(
            anchorRectInScreen: compactAnchor,
            windowFrameInScreen: compactWindow,
            visibleScreenFrame: compactScreen,
            panelSize: ChromeExtensionPopupPanelController.preferredPanelSize(for: museRecord)
        )
        #expect(clampedFrame.height <= compactScreen.height - 20)
        #expect(clampedFrame.minY >= compactScreen.minY + ChromeExtensionPopupPanelController.screenBottomMargin)
        #expect(clampedFrame.maxY <= compactScreen.maxY)

        // Browser font-size / minimum-font-size / zoom settings MUST apply to http(s) tabs
        // and NEVER inject CSS or non-zero zoom into `chrome-extension://` tabs.
        let suiteName = "com.projectprism.tests.ext-iso.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        _ = NSApplication.shared
        let extManager = ChromeExtensionManager(storageDirectoryURL: tempRoot)
        let coreService = PrismCoreService(dataDir: ":memory:")
        let controller = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://example.com/login",
            preferencesStore: defaults,
            bookmarkHistoryStore: BookmarkHistoryStore(
                storageURL: tempRoot.appendingPathComponent("bookmarks.json")
            ),
            isIncognito: false,
            extensionManager: extManager
        )
        controller.window?.isReleasedWhenClosed = false
        defer {
            controller.window?.orderOut(nil as Any?)
            controller.close()
        }

        let webTab = try #require(controller.tabManager.tabs.first)
        let extTab = controller.tabManager.createTab(
            url: "chrome-extension://nngceckbapebfimnlniiiahkandclblb/popup/index.html",
            select: false
        )

        // Apply aggressive browser font size (24pt), minimum font size (18pt), and 150% page zoom.
        controller.typographyAndZoomApplier.applyTypography(
            preset: .veryLarge,
            defaultFontSizePt: 24,
            minimumFontSizePt: 18,
            fontFamily: .georgia
        )
        controller.applyDefaultPageZoomPercent(150)

        let webHandle = try #require(webTab.cefHost)
        let extHandle = try #require(extTab.cefHost)

        // HTTP(S) webpage tab gets zoomed and receives the typography override CSS.
        #expect(abs(prism_cef_host_get_zoom_level(webHandle)) > 0.5)
        var webScriptBuf = [CChar](repeating: 0, count: 16_384)
        let webScriptLen = prism_cef_host_copy_last_user_script(webHandle, &webScriptBuf, webScriptBuf.count)
        #expect(webScriptLen > 0)
        let webScript = webScriptBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        #expect(webScript.contains(TypographyAndZoomApplier.injectedStyleElementID))

        // `chrome-extension://` tab stays strictly at 0.0 (100% zoom) with ZERO typography CSS injected.
        #expect(prism_cef_host_get_zoom_level(extHandle) == 0.0)
        var extScriptBuf = [CChar](repeating: 0, count: 4_096)
        let extScriptLen = prism_cef_host_copy_last_user_script(extHandle, &extScriptBuf, extScriptBuf.count)
        let extScript = extScriptLen > 0
            ? extScriptBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            : ""
        #expect(!extScript.contains(TypographyAndZoomApplier.injectedStyleElementID))
    }

    // MARK: 10. Bitwarden Passkey / FIDO2 Popout Window Preservation (`chrome.windows.create`)

    @Test("prism_cef_is_allowed_extension_popout_url preserves Bitwarden Passkey/FIDO2 popout URLs and rejects rogue http(s)/chrome/traversal URLs")
    @MainActor
    func bitwardenPasskeyPopoutURLAndManagedWindowWhitelist() {
        func check(_ url: String) -> Bool {
            url.withCString { prism_cef_is_allowed_extension_popout_url($0) }
        }

        // Legitimate Bitwarden Passkey (FIDO2), unlock, and view-item popouts created via `chrome.windows.create`.
        let bitwardenFido2URL =
            "chrome-extension://nngceckbapebfimnlniiiahkandclblb/popup/index.html?uilocation=popout&singleActionPopout=vault_Fido2Popout_abc123#/fido2?sessionId=abc123&fallbackSupported=true"
        let bitwardenUnlockURL =
            "chrome-extension://nngceckbapebfimnlniiiahkandclblb/popup/index.html?uilocation=popout&singleActionPopout=vault_unlock"
        let musePanelURL =
            "chrome-extension://jnakhhjmpmoohbjgfccbccfoifnmbdjd/panel/index.html"

        #expect(check(bitwardenFido2URL) == true)
        #expect(check(bitwardenUnlockURL) == true)
        #expect(check(musePanelURL) == true)

        // Rogue / invalid / non-extension URLs MUST remain suppressed by `PrismChromeWindowSuppressorClient`.
        #expect(prism_cef_is_allowed_extension_popout_url(nil) == false)
        #expect(check("") == false)
        #expect(check("about:blank") == false)
        #expect(check("https://chromewebstore.google.com/detail/bitwarden/nngceckbapebfimnlniiiahkandclblb") == false)
        #expect(check("http://127.0.0.1:8080/popup") == false)
        #expect(check("chrome://settings") == false)
        #expect(check("javascript:alert(1)") == false)
        #expect(check("chrome-extension://invalidshortid/popup.html") == false)
        #expect(check("chrome-extension://nngceckbapebfimnlniiiahkandclblz/popup.html") == false) // 'z' outside [a-p]
        #expect(check("chrome-extension://nngceckbapebfimnlniiiahkandclblb/") == false) // empty resource path
        #expect(check("chrome-extension://nngceckbapebfimnlniiiahkandclblb/../etc/passwd") == false) // traversal

        // Managed extension popout & pending-classification identifiers MUST be whitelisted by PrismAppDelegate.
        final class MockBridgedContentView: NSView {}
        let popoutWin = ChromeTestNativeWidgetMacNSWindow(
            contentRect: NSRect(x: -3100, y: -3100, width: 400, height: 570),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        popoutWin.isReleasedWhenClosed = false
        popoutWin.contentView = MockBridgedContentView(frame: NSRect(x: 0, y: 0, width: 400, height: 570))
        popoutWin.identifier = NSUserInterfaceItemIdentifier("com.projectprism.cef.managed-extension-popout")
        defer { popoutWin.orderOut(nil) }
        #expect(PrismAppDelegate.isUnexpectedChromiumWindow(popoutWin) == false)

        let pendingWin = ChromeTestNativeWidgetMacNSWindow(
            contentRect: NSRect(x: -3050, y: -3050, width: 400, height: 570),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        pendingWin.isReleasedWhenClosed = false
        pendingWin.contentView = MockBridgedContentView(frame: NSRect(x: 0, y: 0, width: 400, height: 570))
        pendingWin.identifier = NSUserInterfaceItemIdentifier("com.projectprism.cef.managed-pending-popout")
        defer { pendingWin.orderOut(nil) }
        #expect(PrismAppDelegate.isUnexpectedChromiumWindow(pendingWin) == false)
    }
}
