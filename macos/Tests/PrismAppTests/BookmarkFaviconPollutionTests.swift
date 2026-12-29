import AppKit
import CefBridge
import Foundation
import PrismAppCore
import PrismCoreService
import Testing

@Suite("Bookmark Favicon Cross-Origin Pollution Defense", .serialized)
@MainActor
struct BookmarkFaviconPollutionTests {

    // MARK: - Helpers

    private func copyHostFaviconURL(_ handle: OpaquePointer) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PRISM_CEF_MAX_URL_LEN))
        let count = prism_cef_host_copy_favicon_url(handle, &buffer, buffer.count)
        guard count > 0 else { return "" }
        return buffer.withUnsafeBufferPointer { ptr in
            String(cString: ptr.baseAddress!)
        }
    }

    private func copyHostURL(_ handle: OpaquePointer) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PRISM_CEF_MAX_URL_LEN))
        let count = prism_cef_host_copy_current_url(handle, &buffer, buffer.count)
        guard count > 0 else { return "" }
        return buffer.withUnsafeBufferPointer { ptr in
            String(cString: ptr.baseAddress!)
        }
    }

    private func makeBareCefHost(id: String, initialURL: String) -> OpaquePointer? {
        id.withCString { tid in
            initialURL.withCString { urlCStr in
                let config = PrismCefHostConfig(
                    target_kind: .mainTab,
                    target_id: tid,
                    initial_url: urlCStr,
                    width: 1200,
                    height: 800
                )
                return prism_cef_host_create(config)
            }
        }
    }

    // MARK: - 1. TabItem Cross-Origin Navigation, History & Address Change Isolation

    @Test("TabItem clears faviconURL immediately on cross-origin navigate, address change, goBack, and goForward")
    func tabItemClearsFaviconAcrossOriginTransitions() throws {
        let coreService = PrismCoreService(dataDir: ":memory:")
        let siteA = "https://nraft-docs.example.invalid/"
        let iconA = "https://nraft-docs.example.invalid/favicon.ico"
        let siteB = "https://shopee.example.invalid/?is_from_login=true"
        let iconB = "https://cdn-shopee.example.invalid/favicon.ico"
        let siteC = "https://mail.example.invalid/mail/u/3/#inbox"
        let siteCSameOrigin = "https://mail.example.invalid/mail/u/3/#sent"
        let iconC = "https://gstatic.example.invalid/favicon_gmail.ico"

        let tab = TabItem(initialURL: siteA, coreService: coreService)
        defer { tab.teardown() }

        let handle = try #require(tab.cefHost)

        // 1) Site A reports its favicon.
        #expect(iconA.withCString { prism_cef_host_notify_favicon_url_change(handle, $0) } == true)
        #expect(tab.faviconURL == iconA)
        #expect(tab.hasResolvedFaviconForCurrentNavigation == true)

        // 2) Navigating in the same tab from Site A to Site B immediately clears Site A's favicon.
        #expect(tab.navigate(to: siteB, coreService: coreService) == true)
        #expect(tab.url == siteB)
        #expect(tab.faviconURL == nil)
        #expect(tab.hasResolvedFaviconForCurrentNavigation == false)
        #expect(copyHostFaviconURL(handle).isEmpty)

        // 3) Site B reports its own favicon, then goBack / goForward must clear faviconURL.
        #expect(iconB.withCString { prism_cef_host_notify_favicon_url_change(handle, $0) } == true)
        #expect(tab.faviconURL == iconB)
        #expect(tab.hasResolvedFaviconForCurrentNavigation == true)

        #expect(tab.goBack(coreService: coreService) == true)
        #expect(tab.url == siteA)
        #expect(tab.faviconURL == nil)
        #expect(tab.hasResolvedFaviconForCurrentNavigation == false)
        #expect(copyHostFaviconURL(handle).isEmpty)

        // Re-seed Site A favicon, then goForward to Site B must clear it as well.
        #expect(iconA.withCString { prism_cef_host_notify_favicon_url_change(handle, $0) } == true)
        #expect(tab.faviconURL == iconA)

        #expect(tab.goForward(coreService: coreService) == true)
        #expect(tab.url == siteB)
        #expect(tab.faviconURL == nil)
        #expect(tab.hasResolvedFaviconForCurrentNavigation == false)
        #expect(copyHostFaviconURL(handle).isEmpty)

        // 4) Cross-origin OnAddressChange clears faviconURL immediately; same-origin route preserves it.
        #expect(iconB.withCString { prism_cef_host_notify_favicon_url_change(handle, $0) } == true)
        #expect(tab.faviconURL == iconB)

        #expect(siteC.withCString { prism_cef_host_notify_address_change(handle, $0) } == true)
        #expect(tab.url == siteC)
        #expect(tab.faviconURL == nil)
        #expect(tab.hasResolvedFaviconForCurrentNavigation == false)
        #expect(copyHostFaviconURL(handle).isEmpty)

        #expect(iconC.withCString { prism_cef_host_notify_favicon_url_change(handle, $0) } == true)
        #expect(tab.faviconURL == iconC)

        #expect(siteCSameOrigin.withCString { prism_cef_host_notify_address_change(handle, $0) } == true)
        #expect(tab.url == siteCSameOrigin)
        #expect(tab.faviconURL == iconC)
        #expect(copyHostFaviconURL(handle) == iconC)
    }

    // MARK: - 2. C++ CefBridge Host Clears `current_favicon_url` Across Navigations

    @Test("prism_cef_host_navigate, go_back, go_forward, and cross-origin address change clear current_favicon_url")
    func cefBridgeClearsCurrentFaviconURLOnCrossOriginTransitions() throws {
        let siteA = "https://nraft-docs.example.invalid/"
        let iconA = "https://nraft-docs.example.invalid/favicon.ico"
        let siteASameOrigin = "https://nraft-docs.example.invalid/calendar"
        let siteB = "https://shopee.example.invalid/"
        let iconB = "https://cdn-shopee.example.invalid/favicon.ico"
        let siteC = "https://mail.example.invalid/mail/u/3/#inbox"

        let handle = try #require(makeBareCefHost(id: "favicon-pollution-bridge-test", initialURL: siteA))
        defer { prism_cef_host_destroy(handle) }

        // Seed favicon on Site A.
        #expect(iconA.withCString { prism_cef_host_notify_favicon_url_change(handle, $0) } == true)
        #expect(copyHostFaviconURL(handle) == iconA)

        // Same-origin address change keeps Site A favicon intact.
        #expect(siteASameOrigin.withCString { prism_cef_host_notify_address_change(handle, $0) } == true)
        #expect(copyHostURL(handle) == siteASameOrigin)
        #expect(copyHostFaviconURL(handle) == iconA)

        // Cross-origin `prism_cef_host_navigate` immediately clears `current_favicon_url`.
        #expect(siteB.withCString { prism_cef_host_navigate(handle, $0) } == true)
        #expect(copyHostURL(handle) == siteB)
        #expect(copyHostFaviconURL(handle).isEmpty)

        // Seed favicon on Site B, then cross-origin `notify_address_change` immediately clears it.
        #expect(iconB.withCString { prism_cef_host_notify_favicon_url_change(handle, $0) } == true)
        #expect(copyHostFaviconURL(handle) == iconB)

        #expect(siteC.withCString { prism_cef_host_notify_address_change(handle, $0) } == true)
        #expect(copyHostURL(handle) == siteC)
        #expect(copyHostFaviconURL(handle).isEmpty)

        // Seed favicon on Site B via navigate, then verify go_back and go_forward clear `current_favicon_url`.
        #expect(siteB.withCString { prism_cef_host_navigate(handle, $0) } == true)
        #expect(iconB.withCString { prism_cef_host_notify_favicon_url_change(handle, $0) } == true)
        #expect(copyHostFaviconURL(handle) == iconB)

        #expect(prism_cef_host_go_back(handle) == true)
        #expect(copyHostURL(handle) == siteA)
        #expect(copyHostFaviconURL(handle).isEmpty)

        #expect(iconA.withCString { prism_cef_host_notify_favicon_url_change(handle, $0) } == true)
        #expect(copyHostFaviconURL(handle) == iconA)

        #expect(prism_cef_host_go_forward(handle) == true)
        #expect(copyHostURL(handle) == siteB)
        #expect(copyHostFaviconURL(handle).isEmpty)
    }

    // MARK: - 3. BrowserWindowController Anti-Pollution Persistence Gate

    @Test("BrowserWindowController never persists prior-site or in-flight loading favicons into another site's bookmark")
    func browserWindowControllerBlocksLoadingAndCrossSiteBookmarkFaviconPollution() throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let notificationCenter = NotificationCenter()
        let bookmarkStore = BookmarkHistoryStore(storageURL: nil)

        let nraftURL = "https://nraft-docs.example.invalid/"
        let nraftIcon = "https://nraft-docs.example.invalid/favicon.ico"
        let shopeeURL = "https://shopee.example.invalid/?mmp_pid=test&is_from_login=true"
        let shopeeIcon = "https://cdn-shopee.example.invalid/favicon.ico"
        let mapsURL = "https://www.example.invalid/maps"
        let mapsIcon = "https://www.example.invalid/images/web_maps_icon_32dp.ico"
        let gmailURL = "https://mail.example.invalid/mail/u/3/#inbox"
        let gmailIcon = "https://gstatic.example.invalid/favicon_gmail_2026_v2.ico"

        _ = try bookmarkStore.merge(
            bookmarks: [
                ImportedBookmark(
                    url: nraftURL,
                    title: "Nraft.do",
                    folderPath: ["書籤列"],
                    sourceBrowser: .chrome,
                    dateAdded: nil,
                    faviconURL: nil
                ),
                ImportedBookmark(
                    url: shopeeURL,
                    title: "Shopee",
                    folderPath: ["書籤列"],
                    sourceBrowser: .chrome,
                    dateAdded: nil,
                    faviconURL: nil
                ),
                ImportedBookmark(
                    url: gmailURL,
                    title: "Gmail",
                    folderPath: ["書籤列"],
                    sourceBrowser: .chrome,
                    dateAdded: nil,
                    faviconURL: nil
                ),
            ],
            history: []
        )

        let controller = BrowserWindowController(
            coreService: coreService,
            initialURL: nraftURL,
            notificationCenter: notificationCenter,
            preferencesStore: nil,
            bookmarkHistoryStore: bookmarkStore
        )
        defer { controller.performCleanupOnClose() }

        let tab = try #require(controller.tabManager.activeTab)
        let handle = try #require(tab.cefHost)

        // 1) Site A (Nraft.do) finishes loading and reports its own favicon -> persists to Nraft.do bookmark.
        #expect(tab.isLoading == false)
        #expect(nraftIcon.withCString { prism_cef_host_notify_favicon_url_change(handle, $0) } == true)
        let nraftBookmark = bookmarkStore.snapshot().bookmarks.first { $0.url == nraftURL }
        #expect(nraftBookmark?.faviconURL == nraftIcon)

        // 2) Navigate the same tab from Nraft.do -> Shopee: Shopee bookmark MUST NOT inherit Nraft.do's icon.
        #expect(tab.navigate(to: shopeeURL, coreService: coreService) == true)
        #expect(tab.faviconURL == nil)
        let shopeeAfterNav = bookmarkStore.snapshot().bookmarks.first { $0.url == shopeeURL }
        #expect(shopeeAfterNav?.faviconURL == nil)

        // 3) While `tab.isLoading == true`, reporting a favicon MUST NOT persist into BookmarkHistoryStore.
        #expect(prism_cef_host_notify_loading_state_change(handle, true, true, false) == true)
        #expect(tab.isLoading == true)
        #expect(nraftIcon.withCString { prism_cef_host_notify_favicon_url_change(handle, $0) } == true)
        let shopeeWhileLoading = bookmarkStore.snapshot().bookmarks.first { $0.url == shopeeURL }
        #expect(shopeeWhileLoading?.faviconURL == nil)

        // Once the real Shopee favicon arrives and loading finishes, only Shopee's own favicon is persisted.
        #expect(shopeeIcon.withCString { prism_cef_host_notify_favicon_url_change(handle, $0) } == true)
        #expect(bookmarkStore.snapshot().bookmarks.first { $0.url == shopeeURL }?.faviconURL == nil)
        #expect(prism_cef_host_notify_loading_state_change(handle, false, true, false) == true)
        #expect(tab.isLoading == false)
        #expect(bookmarkStore.snapshot().bookmarks.first { $0.url == shopeeURL }?.faviconURL == shopeeIcon)

        // 4) Navigate to Maps, receive Maps icon, then transition cross-origin to Gmail:
        //    Gmail bookmark MUST NOT receive Maps icon, and only updates after Gmail finishes loading with Gmail icon.
        #expect(tab.navigate(to: mapsURL, coreService: coreService) == true)
        #expect(mapsIcon.withCString { prism_cef_host_notify_favicon_url_change(handle, $0) } == true)
        #expect(tab.faviconURL == mapsIcon)

        #expect(prism_cef_host_notify_loading_state_change(handle, true, true, false) == true)
        #expect(gmailURL.withCString { prism_cef_host_notify_address_change(handle, $0) } == true)
        #expect(tab.faviconURL == nil)
        #expect(bookmarkStore.snapshot().bookmarks.first { $0.url == gmailURL }?.faviconURL == nil)

        #expect(gmailIcon.withCString { prism_cef_host_notify_favicon_url_change(handle, $0) } == true)
        // Still loading -> not yet persisted.
        #expect(bookmarkStore.snapshot().bookmarks.first { $0.url == gmailURL }?.faviconURL == nil)

        #expect(prism_cef_host_notify_loading_state_change(handle, false, true, false) == true)
        #expect(bookmarkStore.snapshot().bookmarks.first { $0.url == gmailURL }?.faviconURL == gmailIcon)
    }
}
