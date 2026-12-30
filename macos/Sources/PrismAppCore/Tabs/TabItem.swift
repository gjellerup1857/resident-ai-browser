import AppKit
import CefBridge
import Foundation
import os
import PrismCoreService

/// Thread-safe context bridging C `OnBeforeResourceLoad` callbacks into Rust `PrismCoreService`.
private final class CefInterceptorContext: Sendable {
    let coreService: PrismCoreService
    let onBlockedHit: @Sendable (String) -> Void

    init(coreService: PrismCoreService, onBlockedHit: @escaping @Sendable (String) -> Void) {
        self.coreService = coreService
        self.onBlockedHit = onBlockedHit
    }
}

private let prismCefRequestInterceptor: PrismRequestInterceptorCallback = {
    requestUrlPtr, sourceUrlPtr, resourceTypePtr, rawContext in
    guard let rawContext else {
        return prism_cef_make_network_decision(false, nil, nil)
    }

    let box = Unmanaged<CefInterceptorContext>.fromOpaque(rawContext).takeUnretainedValue()
    let requestUrl = String(cString: requestUrlPtr)
    let sourceUrl = String(cString: sourceUrlPtr)
    let resourceType = String(cString: resourceTypePtr)

    let decision = box.coreService.evaluateNetworkRequest(
        requestUrl: requestUrl,
        sourceUrl: sourceUrl,
        resourceType: resourceType
    )

    if decision.block {
        box.onBlockedHit(sourceUrl)
    }

    return prism_cef_make_network_decision(
        decision.block,
        decision.redirectUrl,
        decision.matchedRule
    )
}

private final class CefLoadEndContext: Sendable {
    let onLoadEnd: @Sendable (String, Int32) -> Void

    init(onLoadEnd: @escaping @Sendable (String, Int32) -> Void) {
        self.onLoadEnd = onLoadEnd
    }
}

private let prismCefLoadEndCallback: PrismLoadEndCallback = {
    _, pageUrlPtr, statusCode, rawContext in
    guard let rawContext else { return }
    let box = Unmanaged<CefLoadEndContext>.fromOpaque(rawContext).takeUnretainedValue()
    let pageUrl = String(cString: pageUrlPtr)
    box.onLoadEnd(pageUrl, statusCode)
}

private final class CefDisplayCallbacksContext: Sendable {
    let onAddressChange: @Sendable (String) -> Void
    let onTitleChange: @Sendable (String) -> Void
    let onLoadingStateChange: @Sendable (Bool, Bool, Bool) -> Void
    let onFaviconURLChange: @Sendable (String) -> Void
    let onBeforePopup: @Sendable (String) -> Void

    init(
        onAddressChange: @escaping @Sendable (String) -> Void,
        onTitleChange: @escaping @Sendable (String) -> Void,
        onLoadingStateChange: @escaping @Sendable (Bool, Bool, Bool) -> Void,
        onFaviconURLChange: @escaping @Sendable (String) -> Void,
        onBeforePopup: @escaping @Sendable (String) -> Void
    ) {
        self.onAddressChange = onAddressChange
        self.onTitleChange = onTitleChange
        self.onLoadingStateChange = onLoadingStateChange
        self.onFaviconURLChange = onFaviconURLChange
        self.onBeforePopup = onBeforePopup
    }
}

private let prismCefAddressChangeCallback: PrismAddressChangeCallback = { _, urlPtr, rawContext in
    guard let rawContext else { return }
    let box = Unmanaged<CefDisplayCallbacksContext>.fromOpaque(rawContext).takeUnretainedValue()
    box.onAddressChange(String(cString: urlPtr))
}

private let prismCefTitleChangeCallback: PrismTitleChangeCallback = { _, titlePtr, rawContext in
    guard let rawContext else { return }
    let box = Unmanaged<CefDisplayCallbacksContext>.fromOpaque(rawContext).takeUnretainedValue()
    box.onTitleChange(String(cString: titlePtr))
}

private let prismCefLoadingStateChangeCallback: PrismLoadingStateChangeCallback = {
    _, isLoading, canGoBack, canGoForward, rawContext in
    guard let rawContext else { return }
    let box = Unmanaged<CefDisplayCallbacksContext>.fromOpaque(rawContext).takeUnretainedValue()
    box.onLoadingStateChange(isLoading, canGoBack, canGoForward)
}

private let prismCefFaviconURLChangeCallback: PrismFaviconURLChangeCallback = {
    _, faviconUrlPtr, rawContext in
    guard let rawContext else { return }
    let box = Unmanaged<CefDisplayCallbacksContext>.fromOpaque(rawContext).takeUnretainedValue()
    box.onFaviconURLChange(String(cString: faviconUrlPtr))
}

private let prismCefBeforePopupCallback: PrismBeforePopupCallback = {
    _, targetUrlPtr, rawContext in
    guard let rawContext else { return }
    let box = Unmanaged<CefDisplayCallbacksContext>.fromOpaque(rawContext).takeUnretainedValue()
    box.onBeforePopup(String(cString: targetUrlPtr))
}

private final class CefPageSourceContext: @unchecked Sendable {
    let completion: @MainActor (String?) -> Void

    init(completion: @escaping @MainActor (String?) -> Void) {
        self.completion = completion
    }
}

private let prismCefPageSourceCallback: PrismCefPageSourceCallback = { htmlPtr, rawContext in
    guard let rawContext else { return }
    let box = Unmanaged<CefPageSourceContext>.fromOpaque(rawContext).takeRetainedValue()
    let html = htmlPtr.map { String(cString: $0) }
    if Thread.isMainThread {
        MainActor.assumeIsolated {
            box.completion(html)
        }
    } else {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                box.completion(html)
            }
        }
    }
}

private final class CefContextMenuContext: @unchecked Sendable {
    let onContextMenu: @Sendable (UInt64, String) -> Void

    init(onContextMenu: @escaping @Sendable (UInt64, String) -> Void) {
        self.onContextMenu = onContextMenu
    }
}

private let prismCefContextMenuCallback: PrismContextMenuCallback = {
    _, menuToken, payloadPtr, rawCtx in
    guard let rawCtx else {
        prism_cef_context_menu_cancel(menuToken)
        return
    }
    let ctx = Unmanaged<CefContextMenuContext>.fromOpaque(rawCtx).takeUnretainedValue()
    let payloadJSON = String(cString: payloadPtr)
    ctx.onContextMenu(menuToken, payloadJSON)
}

/// Non-isolated lifecycle owner guaranteeing deterministic teardown of `PrismCefHostHandle`
/// and retained C callback contexts even if a `TabItem` is deallocated from any thread.
public final class CefHostBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: OpaquePointer?
    private var interceptorCtx: UnsafeMutableRawPointer?
    private var loadEndCtx: UnsafeMutableRawPointer?
    private var displayCtx: UnsafeMutableRawPointer?
    private var contextMenuCtx: UnsafeMutableRawPointer?

    init(
        handle: OpaquePointer,
        interceptorCtx: UnsafeMutableRawPointer,
        loadEndCtx: UnsafeMutableRawPointer,
        displayCtx: UnsafeMutableRawPointer,
        contextMenuCtx: UnsafeMutableRawPointer? = nil
    ) {
        self.handle = handle
        self.interceptorCtx = interceptorCtx
        self.loadEndCtx = loadEndCtx
        self.displayCtx = displayCtx
        self.contextMenuCtx = contextMenuCtx
    }

    public var rawHandle: OpaquePointer? {
        lock.lock()
        defer { lock.unlock() }
        return handle
    }

    public var isTornDown: Bool {
        lock.lock()
        defer { lock.unlock() }
        return handle == nil
    }

    public func teardown() {
        lock.lock()
        let releasedHandle = handle
        let releasedInterceptor = interceptorCtx
        let releasedLoadEnd = loadEndCtx
        let releasedDisplay = displayCtx
        let releasedContextMenu = contextMenuCtx
        handle = nil
        interceptorCtx = nil
        loadEndCtx = nil
        displayCtx = nil
        contextMenuCtx = nil
        lock.unlock()

        if let releasedHandle {
            prism_cef_host_register_request_interceptor(releasedHandle, nil, nil)
            prism_cef_host_register_load_end_callback(releasedHandle, nil, nil)
            prism_cef_host_register_display_callbacks(releasedHandle, PrismCefDisplayCallbacks(), nil)
            prism_cef_host_set_context_menu_callback(releasedHandle, nil, nil)
            prism_cef_host_close_embedded_devtools(releasedHandle)
            prism_cef_host_destroy(releasedHandle)
        }
        if let releasedInterceptor {
            Unmanaged<CefInterceptorContext>.fromOpaque(releasedInterceptor).release()
        }
        if let releasedLoadEnd {
            Unmanaged<CefLoadEndContext>.fromOpaque(releasedLoadEnd).release()
        }
        if let releasedDisplay {
            Unmanaged<CefDisplayCallbacksContext>.fromOpaque(releasedDisplay).release()
        }
        if let releasedContextMenu {
            Unmanaged<CefContextMenuContext>.fromOpaque(releasedContextMenu).release()
        }
    }

    deinit {
        teardown()
    }
}

/// Brave-aligned accent colors for native browser tab groups.
public enum TabGroupColor: String, CaseIterable, Sendable, Codable, Equatable, Hashable {
    case blue
    case purple
    case pink
    case red
    case orange
    case yellow
    case green
    case cyan

    public var displayName: String {
        switch self {
        case .blue: return "藍色"
        case .purple: return "紫色"
        case .pink: return "粉紅"
        case .red: return "紅色"
        case .orange: return "橘色"
        case .yellow: return "黃色"
        case .green: return "綠色"
        case .cyan: return "青色"
        }
    }

    public var nsColor: NSColor {
        switch self {
        case .blue: return NSColor(srgbRed: 0.35, green: 0.58, blue: 1.00, alpha: 1.0)
        case .purple: return NSColor(srgbRed: 0.67, green: 0.46, blue: 0.98, alpha: 1.0)
        case .pink: return NSColor(srgbRed: 0.96, green: 0.43, blue: 0.69, alpha: 1.0)
        case .red: return NSColor(srgbRed: 0.95, green: 0.38, blue: 0.36, alpha: 1.0)
        case .orange: return NSColor(srgbRed: 0.98, green: 0.60, blue: 0.27, alpha: 1.0)
        case .yellow: return NSColor(srgbRed: 0.96, green: 0.78, blue: 0.25, alpha: 1.0)
        case .green: return NSColor(srgbRed: 0.29, green: 0.80, blue: 0.48, alpha: 1.0)
        case .cyan: return NSColor(srgbRed: 0.25, green: 0.78, blue: 0.88, alpha: 1.0)
        }
    }
}

/// Named, color-coded tab group owned by a window's `TabManager`.
/// Supports both user-created Brave/Chrome groups and auto-managed AI Control groups
/// (`isAiManaged == true`) that highlight tabs actively operated by any AI channel without
/// interrupting the user's active tab or OS focus.
public struct TabGroup: Identifiable, Sendable, Equatable, Hashable {
    public let id: UUID
    public var name: String
    public var color: TabGroupColor
    public var isAiManaged: Bool
    public var isAiActivelyOperating: Bool
    public var isCollapsed: Bool
    public var aiAgentLabel: String?

    public init(
        id: UUID = UUID(),
        name: String,
        color: TabGroupColor = .blue,
        isAiManaged: Bool = false,
        isAiActivelyOperating: Bool = false,
        isCollapsed: Bool = false,
        aiAgentLabel: String? = nil
    ) {
        self.id = id
        self.name = name
        self.color = color
        self.isAiManaged = isAiManaged
        self.isAiActivelyOperating = isAiActivelyOperating
        self.isCollapsed = isCollapsed
        self.aiAgentLabel = aiAgentLabel
    }
}

/// Represents a single isolated browser tab backed by its own `PrismCefHostHandle` and native `NSView`,
/// with full support for stateful hibernation (physical CEF teardown), `< 300ms` fast wake,
/// live CEF display/popup synchronization, zoom, find-in-page, stop loading, and view resize/focus.
@MainActor
public final class TabItem: Identifiable, HibernatableTab {
    public static let zoomStep: Double = 0.5
    public static let minZoomLevel: Double = -3.0
    public static let maxZoomLevel: Double = 5.0

    public let id: UUID
    public let targetID: String
    public let isIncognito: Bool
    public private(set) var title: String
    public private(set) var url: String
    public private(set) var faviconURL: String?
    /// `true` only after the current navigation/origin has explicitly reported a non-empty
    /// favicon URL from CEF (`OnFaviconURLChange` or matching host metadata), preventing
    /// stale icons from a previous page from being persisted onto a newly navigated site.
    public private(set) var hasResolvedFaviconForCurrentNavigation: Bool = false
    public private(set) var isLoading: Bool
    public private(set) var canGoBack: Bool
    public private(set) var canGoForward: Bool
    public private(set) var blockedCount: Int
    public private(set) var loadEndCount: Int = 0
    public private(set) var zoomLevel: Double = 0.0
    public private(set) var lastFindQuery: String = ""
    public var shieldMode: ShieldMode
    /// Whether this tab is pinned to the leading pinned cluster (compact icon-only width, protected from accidental close).
    public private(set) var isPinned: Bool = false
    /// Whether this tab's audio output is muted via `CefBrowserHost::SetAudioMuted`.
    public private(set) var isAudioMuted: Bool = false
    /// Optional owning `TabGroup.id` when this tab belongs to a color-coded tab group.
    public private(set) var groupID: UUID?
    /// Whether this tab is currently controlled/accessed by any AI channel (MCP, Ora AI, Relay, SidePanel Bridge).
    public private(set) var isAiControlled: Bool = false
    /// Human-readable label describing the AI source currently operating this tab (e.g. `"AI (MCP)"`, `"Multi-AI Relay"`).
    public private(set) var aiControlSource: String?
    /// Timestamp of the most recent AI operation on this tab.
    public private(set) var lastAiActivityAt: Date?

    /// Whether this tab is currently hibernated with its `PrismCefHostHandle` physically destroyed.
    public private(set) var isHibernated: Bool = false
    /// Protects AI-controlled background tabs from idle or memory-pressure hibernation while operating.
    public var isProtectedFromHibernation: Bool { isAiControlled }
    /// Timestamp of the tab's most recent active interaction (used for 15-min idle & LRU eviction).
    public var lastActiveAt: Date
    /// Most recent non-sensitive hibernation snapshot while hibernated (`nil` when live).
    public private(set) var hibernatedRecord: HibernatedTabRecord?

    /// Backing C/ObjC++ CEF host box exposing the underlying `OpaquePointer` (`PrismCefHostHandle *`).
    public private(set) var cefHostBox: CefHostBox

    /// Last observed blocked-request counter for the *current* `CefHost` instance.
    /// Reset to `0` whenever a new `CefHost` is allocated after wake so cumulative
    /// `blockedCount` increments immediately on the first post-wake ad block.
    private var lastHostBlockedCount: Int = 0

    private let coreService: PrismCoreService
    private let initialSize: CGSize
    private let callbackRelay: MainActorTabCallbackRelay

    /// Convenience accessor returning the active `PrismCefHostHandle` pointer (nil after teardown/hibernation).
    public var cefHost: OpaquePointer? {
        cefHostBox.rawHandle
    }

    /// Native AppKit `NSView` provided by `CefBridge` for this tab (nil while hibernated or torn down).
    public var hostView: NSView? {
        guard let handle = cefHost else { return nil }
        return prism_cef_host_get_view(handle)
    }

    /// Canonical origin (`scheme://host[:port]`) for per-site Prism Shields lookup.
    public var currentOrigin: String {
        AddressBarInputResolver.origin(for: url)
    }

    /// Whether this tab currently displays a native in-tab Prism page
    /// (`prism://newtab`, `prism://settings/*`, `prism://history`, `prism://bookmarks`,
    /// `prism://downloads`, or `view-source:http(s)://...`).
    public var isInternalPage: Bool {
        Self.isNativeInternalURL(url)
    }

    /// Whether this tab currently renders a native `view-source:` document viewer.
    public var isViewSourcePage: Bool {
        AddressBarInputResolver.isViewSourceURL(url)
    }

    private static func isNativeInternalURL(_ urlString: String) -> Bool {
        AddressBarInputResolver.isInternalPageURL(urlString)
            || AddressBarInputResolver.isViewSourceURL(urlString)
    }

    private static func hasDifferentOrigin(_ lhs: String, _ rhs: String) -> Bool {
        let lhsOrigin = AddressBarInputResolver.origin(for: lhs)
        let rhsOrigin = AddressBarInputResolver.origin(for: rhs)
        if lhsOrigin != rhsOrigin {
            return true
        }
        if lhsOrigin == "about:blank" {
            return lhs.caseInsensitiveCompare(rhs) != .orderedSame
        }
        return false
    }

    /// Whether this tab currently displays the native New Tab Dashboard (`prism://newtab`).
    public var isNewTabPage: Bool {
        AddressBarInputResolver.isNewTabURL(url)
    }

    /// Whether this tab currently displays the native in-tab Settings page (`prism://settings/*`).
    public var isSettingsPage: Bool {
        AddressBarInputResolver.isSettingsURL(url)
    }

    /// Whether this tab currently displays the native History management page (`prism://history`).
    public var isHistoryPage: Bool {
        AddressBarInputResolver.isHistoryURL(url)
    }

    /// Whether this tab currently displays the native Bookmarks Manager page (`prism://bookmarks`).
    public var isBookmarksPage: Bool {
        AddressBarInputResolver.isBookmarksURL(url)
    }

    /// Whether this tab currently displays the native Downloads management page (`prism://downloads`).
    public var isDownloadsPage: Bool {
        AddressBarInputResolver.isDownloadsURL(url)
    }

    public var isTornDown: Bool {
        cefHostBox.isTornDown
    }

    /// Lightweight per-tab navigation stacks bridging native `prism://` routes and live CEF history.
    private var internalBackStack: [String] = []
    private var internalForwardStack: [String] = []
    /// Number of consecutive external-to-external CEF navigations since the last internal page transition.
    private var externalDepthSinceInternal: Int = 0
    private var isNavigatingToExternalURL: Bool = false

    var onStateUpdated: ((TabItem) -> Void)?
    var onSiteBlockedHit: ((TabItem, String, Int) -> Void)?
    var onWillDestroyCefHost: ((TabItem, OpaquePointer) -> Void)?
    var onPopupRequested: ((TabItem, String) -> Void)?
    public var onContextMenuRequested: ((TabItem, UInt64, String) -> Void)?

    public init(
        id: UUID = UUID(),
        initialURL: String = AddressBarInputResolver.defaultHomeURL,
        coreService: PrismCoreService,
        searchEngine: SearchEnginePreference = .google,
        initialSize: CGSize = CGSize(width: 1200, height: 800),
        createdAt: Date = Date(),
        isIncognito: Bool = false,
        extendedSearchEngine: ExtendedSearchEngine? = nil
    ) {
        let resolvedURL: String
        if let extendedSearchEngine {
            resolvedURL = AddressBarInputResolver.resolve(initialURL, extendedSearchEngine: extendedSearchEngine)
        } else {
            resolvedURL = AddressBarInputResolver.resolve(initialURL, searchEngine: searchEngine)
        }
        let isInternal = Self.isNativeInternalURL(resolvedURL)
        let cefInitialURL = isInternal ? AddressBarInputResolver.blankURL : resolvedURL
        let origin = AddressBarInputResolver.origin(for: resolvedURL)
        let targetID = "tab-\(id.uuidString.lowercased())"

        self.id = id
        self.targetID = targetID
        self.isIncognito = isIncognito
        self.url = resolvedURL
        self.title = AddressBarInputResolver.displayTitle(for: resolvedURL)
        self.faviconURL = nil
        self.isLoading = false
        self.canGoBack = false
        self.canGoForward = false
        self.blockedCount = 0
        self.shieldMode = isInternal ? .standard : coreService.getShieldMode(origin: origin)
        self.lastActiveAt = createdAt
        self.coreService = coreService
        self.initialSize = initialSize

        let relay = MainActorTabCallbackRelay()
        self.callbackRelay = relay
        self.cefHostBox = Self.allocateCefHostBox(
            targetID: targetID,
            initialURL: cefInitialURL,
            initialSize: initialSize,
            isIncognito: isIncognito,
            coreService: coreService,
            callbackRelay: relay
        )

        relay.attach(self)
        syncNavigationMetadataFromHost(coreService: coreService)
        if let handle = cefHost {
            prism_cef_host_refresh_view_display(handle)
        }
    }

    // MARK: - Hibernation & Fast Wake (`HibernatableTab`)

    /// Marks this tab active at `date` (resetting its idle hibernation countdown).
    public func markActive(at date: Date = Date()) {
        lastActiveAt = date
    }

    /// Hibernates this tab through `coordinator`, physically destroying its `CefHost` after
    /// saving a sanitized non-sensitive snapshot.
    @discardableResult
    public func hibernate(
        using coordinator: TabHibernationCoordinator,
        force: Bool = false
    ) -> HibernatedTabRecord? {
        coordinator.hibernate(tab: self, force: force)
    }

    /// Wakes this tab through `coordinator` if it is currently hibernated (`< 300ms` SLA).
    @discardableResult
    public func wakeIfNeeded(using coordinator: TabHibernationCoordinator) -> HibernationWakeResult? {
        coordinator.wakeIfNeeded(tab: self)
    }

    /// Sets the host's current scroll position (captured on hibernation and restored on wake).
    public func setScrollOffset(x: Double, y: Double) {
        guard let handle = cefHost else { return }
        prism_cef_host_set_scroll_offset(handle, x, y)
    }

    /// Sets the host's form state JSON (scrubbed by both CefBridge C++ and Swift sanitizer).
    public func setFormStateJSON(_ json: String) {
        guard let handle = cefHost else { return }
        json.withCString { ptr in
            prism_cef_host_set_form_state_json(handle, ptr)
        }
    }

    public func releaseCefHostForHibernation() {
        // Notify observers (e.g. DualTargetCdpBridge) BEFORE tearing down the C++ host
        // so stale pointer-keyed entries cannot suffer heap-address ABA reuse.
        if let handle = cefHost {
            onWillDestroyCefHost?(self, handle)
        }
        lastHostBlockedCount = 0
        // Preserve `onStateUpdated`, `onSiteBlockedHit`, `onWillDestroyCefHost`, and `onPopupRequested`
        // so the tab seamlessly resumes after wake.
        cefHostBox.teardown()
    }

    public func markHibernated(record: HibernatedTabRecord) {
        isHibernated = true
        isLoading = false
        url = record.url
        title = record.title
        hibernatedRecord = record
        onStateUpdated?(self)
    }

    public func restoreCefHostFromHibernation(record: HibernatedTabRecord) {
        // Ensure any prior handle is cleanly detached and released before allocating a fresh host.
        if let handle = cefHost {
            onWillDestroyCefHost?(self, handle)
        }
        cefHostBox.teardown()
        // Reset per-host baseline to 0 while preserving cumulative `blockedCount` across wakes.
        lastHostBlockedCount = 0

        let resolvedURL = AddressBarInputResolver.resolve(record.url)
        let isInternal = Self.isNativeInternalURL(resolvedURL)
        let cefInitialURL = isInternal ? AddressBarInputResolver.blankURL : resolvedURL
        let rebuiltBox = Self.allocateCefHostBox(
            targetID: targetID,
            initialURL: cefInitialURL,
            initialSize: initialSize,
            isIncognito: isIncognito,
            coreService: coreService,
            callbackRelay: callbackRelay
        )
        cefHostBox = rebuiltBox
        callbackRelay.attach(self)

        if let handle = rebuiltBox.rawHandle {
            if !isInternal && !record.title.isEmpty {
                record.title.withCString { titlePtr in
                    prism_cef_host_set_title(handle, titlePtr)
                }
            }
            prism_cef_host_set_scroll_offset(handle, record.scrollX, record.scrollY)
            let safeFormJson = HibernationFormSanitizer.sanitize(record.nonSensitiveFormJson)
            safeFormJson.withCString { formPtr in
                prism_cef_host_set_form_state_json(handle, formPtr)
            }
            if zoomLevel != 0.0 {
                prism_cef_host_set_zoom_level(handle, zoomLevel)
            }
            if isAudioMuted {
                prism_cef_host_set_audio_muted(handle, true)
            }
            prism_cef_host_refresh_view_display(handle)
        }

        url = resolvedURL
        title = isInternal
            ? AddressBarInputResolver.displayTitle(for: resolvedURL)
            : (record.title.isEmpty ? AddressBarInputResolver.displayTitle(for: resolvedURL) : record.title)
        if isInternal {
            faviconURL = nil
            shieldMode = .standard
        }
        hasResolvedFaviconForCurrentNavigation = false
        isHibernated = false
        isLoading = false
        hibernatedRecord = nil
        lastActiveAt = Date()
        syncNavigationMetadataFromHost(coreService: coreService)
        onStateUpdated?(self)
    }

    // MARK: - Navigation, Zoom, Find & Live CEF Controls

    /// Smoothly updates this tab's internal Settings route (`prism://settings/...`) in place
    /// when the user switches sections or Autofill subpages in the in-tab Brave Settings sidebar.
    public func updateInternalSettingsRoute(
        to tab: SettingsTab,
        autofillSubpage: AutofillSubpage? = nil
    ) {
        let nextURL: String
        let nextTitle: String
        if tab == .autofill, let subpage = autofillSubpage {
            nextURL = subpage.settingsURL
            nextTitle = subpage.pageTitle
        } else {
            nextURL = tab.settingsURL
            nextTitle = tab.pageTitle
        }
        if let handle = cefHost {
            _ = prism_cef_host_stop_loading(handle)
        }
        url = nextURL
        title = nextTitle
        faviconURL = nil
        hasResolvedFaviconForCurrentNavigation = false
        isLoading = false
        shieldMode = .standard
        lastActiveAt = Date()
        onStateUpdated?(self)
    }

    @discardableResult
    public func navigate(
        to rawInput: String,
        coreService: PrismCoreService,
        searchEngine: SearchEnginePreference = .google,
        extendedSearchEngine: ExtendedSearchEngine? = nil
    ) -> Bool {
        guard let handle = cefHost else { return false }
        let resolvedURL: String
        if let extendedSearchEngine {
            resolvedURL = AddressBarInputResolver.resolve(rawInput, extendedSearchEngine: extendedSearchEngine)
        } else {
            resolvedURL = AddressBarInputResolver.resolve(rawInput, searchEngine: searchEngine)
        }
        lastActiveAt = Date()

        // Native internal Prism routes (`prism://newtab`, `prism://settings/*`, `view-source:`) are rendered by
        // pure SwiftUI/AppKit overlays and must never be dispatched to CEF (avoids ERR_UNKNOWN_URL_SCHEME).
        if Self.isNativeInternalURL(resolvedURL) {
            if !url.isEmpty && url.caseInsensitiveCompare(resolvedURL) != .orderedSame {
                internalBackStack.append(url)
                internalForwardStack.removeAll()
            }
            externalDepthSinceInternal = 0
            _ = prism_cef_host_stop_loading(handle)
            url = resolvedURL
            title = AddressBarInputResolver.displayTitle(for: resolvedURL)
            faviconURL = nil
            hasResolvedFaviconForCurrentNavigation = false
            isLoading = false
            shieldMode = .standard
            canGoBack = !internalBackStack.isEmpty || prism_cef_host_can_go_back(handle)
            canGoForward = !internalForwardStack.isEmpty
            onStateUpdated?(self)
            return true
        }

        let previousURL = self.url
        let previousFaviconURL = self.faviconURL
        let previousHasResolvedFavicon = self.hasResolvedFaviconForCurrentNavigation
        let wasInternalPage = self.isInternalPage
        if Self.hasDifferentOrigin(previousURL, resolvedURL) {
            faviconURL = nil
        }
        hasResolvedFaviconForCurrentNavigation = false
        isLoading = true
        isNavigatingToExternalURL = true
        let accepted = resolvedURL.withCString { cUrl in
            prism_cef_host_navigate(handle, cUrl)
        }
        isNavigatingToExternalURL = false

        if accepted {
            if wasInternalPage {
                if !previousURL.isEmpty {
                    internalBackStack.append(previousURL)
                }
                internalForwardStack.removeAll()
                externalDepthSinceInternal = 0
                // Update URL immediately so live CEF async callbacks are not suppressed as internal-page echoes.
                url = resolvedURL
                title = AddressBarInputResolver.displayTitle(for: resolvedURL)
            } else {
                internalForwardStack.removeAll()
                if !internalBackStack.isEmpty {
                    externalDepthSinceInternal += 1
                }
            }
            // Do NOT fabricate a second `OnLoadEnd` here: `CefBridge` dispatches `OnLoadEnd`
            // synchronously in bridge-host mode and asynchronously from `CefLoadHandler::OnLoadEnd`
            // when linked against live CEF (`PRISM_HAS_CEF=1`).
            syncNavigationMetadataFromHost(coreService: coreService, previousURL: previousURL)
        } else {
            faviconURL = previousFaviconURL
            hasResolvedFaviconForCurrentNavigation = previousHasResolvedFavicon
            isLoading = false
            syncBlockedCountFromHost(sourceUrl: resolvedURL)
        }

        prism_cef_host_refresh_view_display(handle)
        onStateUpdated?(self)
        return accepted
    }

    @discardableResult
    public func goBack(coreService: PrismCoreService) -> Bool {
        guard let handle = cefHost else { return false }
        lastActiveAt = Date()
        let previousURL = self.url
        let previousFaviconURL = self.faviconURL
        let previousHasResolvedFavicon = self.hasResolvedFaviconForCurrentNavigation

        // When on a web page navigated multiple hops past an internal page, step back through CEF first.
        if !isInternalPage && externalDepthSinceInternal > 0 {
            faviconURL = nil
            hasResolvedFaviconForCurrentNavigation = false
            if prism_cef_host_go_back(handle) {
                externalDepthSinceInternal -= 1
                internalForwardStack.removeAll()
                syncNavigationMetadataFromHost(coreService: coreService, previousURL: previousURL)
                prism_cef_host_refresh_view_display(handle)
                onStateUpdated?(self)
                return true
            }
            faviconURL = previousFaviconURL
            hasResolvedFaviconForCurrentNavigation = previousHasResolvedFavicon
        }

        if let backURL = internalBackStack.popLast() {
            if !url.isEmpty {
                internalForwardStack.append(url)
            }
            return transitionToHistoryURL(backURL, handle: handle, coreService: coreService)
        }

        faviconURL = nil
        hasResolvedFaviconForCurrentNavigation = false
        guard prism_cef_host_go_back(handle) else {
            faviconURL = previousFaviconURL
            hasResolvedFaviconForCurrentNavigation = previousHasResolvedFavicon
            return false
        }
        internalForwardStack.removeAll()
        syncNavigationMetadataFromHost(coreService: coreService, previousURL: previousURL)
        prism_cef_host_refresh_view_display(handle)
        onStateUpdated?(self)
        return true
    }

    @discardableResult
    public func goForward(coreService: PrismCoreService) -> Bool {
        guard let handle = cefHost else { return false }
        lastActiveAt = Date()
        let previousURL = self.url
        let previousFaviconURL = self.faviconURL
        let previousHasResolvedFavicon = self.hasResolvedFaviconForCurrentNavigation

        if !isInternalPage {
            faviconURL = nil
            hasResolvedFaviconForCurrentNavigation = false
            if prism_cef_host_go_forward(handle) {
                if !internalBackStack.isEmpty {
                    externalDepthSinceInternal += 1
                }
                syncNavigationMetadataFromHost(coreService: coreService, previousURL: previousURL)
                prism_cef_host_refresh_view_display(handle)
                onStateUpdated?(self)
                return true
            }
            faviconURL = previousFaviconURL
            hasResolvedFaviconForCurrentNavigation = previousHasResolvedFavicon
        }

        if let nextURL = internalForwardStack.popLast() {
            if !url.isEmpty {
                internalBackStack.append(url)
            }
            return transitionToHistoryURL(nextURL, handle: handle, coreService: coreService)
        }

        return false
    }

    @discardableResult
    public func reload(coreService: PrismCoreService) -> Bool {
        guard let handle = cefHost else { return false }
        lastActiveAt = Date()
        if isInternalPage {
            isLoading = false
            onStateUpdated?(self)
            return true
        }
        isLoading = true
        let reloaded = prism_cef_host_reload(handle)
        if reloaded {
            // `isLoading` is cleared by `handleLoadEnd` / `OnLoadingStateChange` when CEF finishes.
            syncNavigationMetadataFromHost(coreService: coreService)
        } else {
            isLoading = false
            syncBlockedCountFromHost(sourceUrl: self.url)
        }
        prism_cef_host_refresh_view_display(handle)
        onStateUpdated?(self)
        return reloaded
    }

    private func transitionToHistoryURL(
        _ targetURL: String,
        handle: OpaquePointer,
        coreService: PrismCoreService
    ) -> Bool {
        let previousURL = self.url
        let previousFaviconURL = self.faviconURL
        let previousHasResolvedFavicon = self.hasResolvedFaviconForCurrentNavigation

        if Self.isNativeInternalURL(targetURL) {
            _ = prism_cef_host_stop_loading(handle)
            url = targetURL
            title = AddressBarInputResolver.displayTitle(for: targetURL)
            faviconURL = nil
            hasResolvedFaviconForCurrentNavigation = false
            isLoading = false
            shieldMode = .standard
            canGoBack = !internalBackStack.isEmpty || prism_cef_host_can_go_back(handle)
            canGoForward = !internalForwardStack.isEmpty
            onStateUpdated?(self)
            return true
        }

        let currentHostURL = Self.readHostURL(handle)
        if currentHostURL == targetURL {
            if Self.hasDifferentOrigin(previousURL, targetURL) {
                faviconURL = nil
                hasResolvedFaviconForCurrentNavigation = false
            }
            url = targetURL
            isLoading = false
            syncNavigationMetadataFromHost(coreService: coreService, previousURL: previousURL)
            prism_cef_host_refresh_view_display(handle)
            onStateUpdated?(self)
            return true
        }

        faviconURL = nil
        hasResolvedFaviconForCurrentNavigation = false
        isLoading = true
        isNavigatingToExternalURL = true
        let accepted = targetURL.withCString { cUrl in
            prism_cef_host_navigate(handle, cUrl)
        }
        isNavigatingToExternalURL = false

        if accepted {
            url = targetURL
            syncNavigationMetadataFromHost(coreService: coreService, previousURL: previousURL)
        } else {
            faviconURL = previousFaviconURL
            hasResolvedFaviconForCurrentNavigation = previousHasResolvedFavicon
            isLoading = false
        }
        prism_cef_host_refresh_view_display(handle)
        onStateUpdated?(self)
        return accepted
    }

    @discardableResult
    public func stopLoading() -> Bool {
        guard let handle = cefHost else { return false }
        let stopped = prism_cef_host_stop_loading(handle)
        isLoading = false
        prism_cef_host_refresh_view_display(handle)
        onStateUpdated?(self)
        return stopped
    }

    @discardableResult
    public func setZoomLevel(_ level: Double) -> Double {
        let clamped = min(max(level, Self.minZoomLevel), Self.maxZoomLevel)
        zoomLevel = clamped
        if let handle = cefHost {
            prism_cef_host_set_zoom_level(handle, clamped)
            zoomLevel = prism_cef_host_get_zoom_level(handle)
        }
        onStateUpdated?(self)
        return zoomLevel
    }

    @discardableResult
    public func zoomIn() -> Double {
        let current = cefHost.map { prism_cef_host_get_zoom_level($0) } ?? zoomLevel
        return setZoomLevel(current + Self.zoomStep)
    }

    @discardableResult
    public func zoomOut() -> Double {
        let current = cefHost.map { prism_cef_host_get_zoom_level($0) } ?? zoomLevel
        return setZoomLevel(current - Self.zoomStep)
    }

    @discardableResult
    public func resetZoom() -> Double {
        setZoomLevel(0.0)
    }

    /// Mutes or unmutes this tab's audio via native CEF `SetAudioMuted` and notifies listeners.
    public func setAudioMuted(_ muted: Bool) {
        let changed = (isAudioMuted != muted)
        isAudioMuted = muted
        if let handle = cefHost {
            prism_cef_host_set_audio_muted(handle, muted)
        }
        if changed {
            onStateUpdated?(self)
        }
    }

    /// Updates pinned state on this tab (ordering invariants are maintained by `TabManager.setTabPinned`).
    public func setPinned(_ pinned: Bool) {
        guard isPinned != pinned else { return }
        isPinned = pinned
        onStateUpdated?(self)
    }

    /// Assigns or removes this tab's owning `TabGroup` identifier.
    public func setGroupID(_ newGroupID: UUID?) {
        guard groupID != newGroupID else { return }
        groupID = newGroupID
        onStateUpdated?(self)
    }

    /// Marks or clears active AI control state on this tab and refreshes its activity timestamp
    /// (preventing memory-pressure hibernation while an AI is actively reading or acting on it).
    public func setAiControlState(controlled: Bool, source: String? = nil, at date: Date = Date()) {
        let normalizedSource = controlled
            ? (source?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? source : "AI")
            : nil
        let changed = (isAiControlled != controlled) || (aiControlSource != normalizedSource)
        isAiControlled = controlled
        aiControlSource = normalizedSource
        if controlled {
            lastAiActivityAt = date
            markActive(at: date)
        } else {
            lastAiActivityAt = nil
        }
        if changed {
            onStateUpdated?(self)
        }
    }

    public func find(query: String, forward: Bool = true, matchCase: Bool = false, findNext: Bool = false) {
        lastFindQuery = query
        guard let handle = cefHost else { return }
        if query.isEmpty {
            prism_cef_host_stop_finding(handle, true)
            return
        }
        query.withCString { cQuery in
            prism_cef_host_find(handle, cQuery, forward, matchCase, findNext)
        }
    }

    public func stopFinding(clearSelection: Bool = true) {
        lastFindQuery = ""
        guard let handle = cefHost else { return }
        prism_cef_host_stop_finding(handle, clearSelection)
    }

    public func resizeView(to size: CGSize) {
        guard let handle = cefHost, size.width > 0, size.height > 0 else { return }
        prism_cef_host_resize_view(handle, Double(size.width), Double(size.height))
    }

    public func focusView() {
        guard let handle = cefHost else { return }
        prism_cef_host_focus_view(handle)
    }

    /// Triggers native Chromium printing for this tab's active browser.
    public func printPage() {
        guard let handle = cefHost else { return }
        prism_cef_host_print(handle)
    }

    /// Opens an independent native Chromium DevTools window attached to this tab.
    public func showDevTools() {
        guard let handle = cefHost else { return }
        prism_cef_host_show_devtools(handle)
    }

    /// Opens the main frame's HTML source via CEF `ViewSource()`.
    public func viewPageSource() {
        guard let handle = cefHost else { return }
        prism_cef_host_view_source(handle)
    }

    /// Asynchronously fetches the main frame's HTML source via `prism_cef_host_get_source`
    /// without retaining `self` or leaking callback context.
    public func fetchPageSource(completion: @escaping @MainActor (String?) -> Void) {
        guard !isInternalPage, let handle = cefHost else {
            completion(nil)
            return
        }
        let context = CefPageSourceContext(completion: completion)
        let rawContext = Unmanaged.passRetained(context).toOpaque()
        prism_cef_host_get_source(handle, prismCefPageSourceCallback, rawContext)
    }

    /// Evaluates a subresource request through this tab's real `CefBridge` `OnBeforeResourceLoad` hook
    /// (`CefBridge` -> `PrismCoreService.evaluateNetworkRequest` -> Rust `adblock-rust`).
    @discardableResult
    public func evaluateSubresourceRequest(
        requestURL: String,
        resourceType: String,
        sourceURL: String? = nil
    ) -> PrismNetworkInterceptDecision {
        guard let handle = cefHost else {
            return prism_cef_make_network_decision(false, nil, nil)
        }

        let effectiveSource = sourceURL ?? self.url
        let decision = requestURL.withCString { reqPtr in
            effectiveSource.withCString { srcPtr in
                resourceType.withCString { typePtr in
                    prism_cef_host_evaluate_resource_request(handle, reqPtr, srcPtr, typePtr)
                }
            }
        }

        syncBlockedCountFromHost(sourceUrl: effectiveSource)
        prism_cef_host_refresh_view_display(handle)
        onStateUpdated?(self)
        return decision
    }

    public func refreshShieldMode(using coreService: PrismCoreService) {
        shieldMode = coreService.getShieldMode(origin: currentOrigin)
        onStateUpdated?(self)
    }

    public func updateTitle(_ newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        title = trimmed
        if let handle = cefHost {
            trimmed.withCString { ptr in
                prism_cef_host_set_title(handle, ptr)
            }
            prism_cef_host_refresh_view_display(handle)
        }
        onStateUpdated?(self)
    }

    /// Dispatches a Chrome DevTools Protocol method directly to this tab's live CEF host
    /// (used by Device Emulation toolbar and inspector helpers). Returns a positive message ID on success.
    @discardableResult
    public func sendDevToolsMethod(_ method: String, paramsJSON: String? = nil) -> Int32 {
        guard !isInternalPage, let handle = cefHost else { return -1 }
        return method.withCString { methodPtr in
            if let paramsJSON, !paramsJSON.isEmpty {
                return paramsJSON.withCString { paramsPtr in
                    prism_cef_host_dispatch_cdp(handle, .mainTab, methodPtr, paramsPtr)
                }
            }
            return prism_cef_host_dispatch_cdp(handle, .mainTab, methodPtr, nil)
        }
    }

    public func teardown() {
        if let handle = cefHost {
            onWillDestroyCefHost?(self, handle)
        }
        onStateUpdated = nil
        onSiteBlockedHit = nil
        onWillDestroyCefHost = nil
        onPopupRequested = nil
        onContextMenuRequested = nil
        hibernatedRecord = nil
        lastHostBlockedCount = 0
        cefHostBox.teardown()
    }

    // MARK: - Internal Callback & Host Sync

    private static func allocateCefHostBox(
        targetID: String,
        initialURL: String,
        initialSize: CGSize,
        isIncognito: Bool,
        coreService: PrismCoreService,
        callbackRelay: MainActorTabCallbackRelay
    ) -> CefHostBox {
        let createdHandle: OpaquePointer? = targetID.withCString { tid in
            initialURL.withCString { urlCStr in
                var config = PrismCefHostConfig(
                    target_kind: .mainTab,
                    target_id: tid,
                    initial_url: urlCStr,
                    width: Double(initialSize.width),
                    height: Double(initialSize.height)
                )
                if isIncognito {
                    return prism_cef_host_create_incognito(&config)
                }
                return prism_cef_host_create(config)
            }
        }

        guard let handle = createdHandle else {
            preconditionFailure("CefBridge failed to allocate PrismCefHostHandle for \(targetID)")
        }

        let interceptorContext = CefInterceptorContext(
            coreService: coreService,
            onBlockedHit: { [callbackRelay] sourceUrl in
                callbackRelay.notifyBlockedHit(sourceUrl: sourceUrl)
            }
        )
        let interceptorPtr = Unmanaged.passRetained(interceptorContext).toOpaque()
        prism_cef_host_register_request_interceptor(handle, prismCefRequestInterceptor, interceptorPtr)

        let loadEndContext = CefLoadEndContext { [callbackRelay] pageUrl, statusCode in
            callbackRelay.notifyLoadEnd(pageUrl: pageUrl, statusCode: statusCode)
        }
        let loadEndPtr = Unmanaged.passRetained(loadEndContext).toOpaque()
        prism_cef_host_register_load_end_callback(handle, prismCefLoadEndCallback, loadEndPtr)

        let displayContext = CefDisplayCallbacksContext(
            onAddressChange: { [callbackRelay] newUrl in
                callbackRelay.notifyAddressChange(newUrl)
            },
            onTitleChange: { [callbackRelay] newTitle in
                callbackRelay.notifyTitleChange(newTitle)
            },
            onLoadingStateChange: { [callbackRelay] isLoading, canGoBack, canGoForward in
                callbackRelay.notifyLoadingStateChange(
                    isLoading: isLoading,
                    canGoBack: canGoBack,
                    canGoForward: canGoForward
                )
            },
            onFaviconURLChange: { [callbackRelay] faviconUrl in
                callbackRelay.notifyFaviconURLChange(faviconUrl)
            },
            onBeforePopup: { [callbackRelay] targetUrl in
                callbackRelay.notifyBeforePopup(targetUrl)
            }
        )
        let displayPtr = Unmanaged.passRetained(displayContext).toOpaque()
        let displayCallbacks = PrismCefDisplayCallbacks(
            on_address_change: prismCefAddressChangeCallback,
            on_title_change: prismCefTitleChangeCallback,
            on_loading_state_change: prismCefLoadingStateChangeCallback,
            on_favicon_url_change: prismCefFaviconURLChangeCallback,
            on_before_popup: prismCefBeforePopupCallback
        )
        prism_cef_host_register_display_callbacks(handle, displayCallbacks, displayPtr)

        let contextMenuContext = CefContextMenuContext { [callbackRelay] menuToken, payloadJSON in
            callbackRelay.notifyContextMenu(menuToken: menuToken, payloadJSON: payloadJSON)
        }
        let contextMenuPtr = Unmanaged.passRetained(contextMenuContext).toOpaque()
        prism_cef_host_set_context_menu_callback(handle, prismCefContextMenuCallback, contextMenuPtr)

        return CefHostBox(
            handle: handle,
            interceptorCtx: interceptorPtr,
            loadEndCtx: loadEndPtr,
            displayCtx: displayPtr,
            contextMenuCtx: contextMenuPtr
        )
    }

    fileprivate func recordBlockedHit(sourceUrl: String) {
        if syncBlockedCountFromHost(sourceUrl: sourceUrl) {
            if let handle = cefHost {
                prism_cef_host_refresh_view_display(handle)
            }
            onStateUpdated?(self)
        }
    }

    fileprivate func handleLoadEnd(pageUrl: String, statusCode: Int32) {
        if isInternalPage && !isNavigatingToExternalURL {
            // Suppress stale CEF `about:blank` or prior-page load callbacks while displaying a native internal page.
            return
        }
        isLoading = false
        loadEndCount += 1
        if !pageUrl.isEmpty {
            if Self.hasDifferentOrigin(url, pageUrl) {
                faviconURL = nil
                hasResolvedFaviconForCurrentNavigation = false
            }
            url = pageUrl
        }
        let hostTitle = Self.readHostTitle(cefHost)
        if !hostTitle.isEmpty {
            title = hostTitle
        } else {
            title = AddressBarInputResolver.displayTitle(for: url)
        }
        _ = syncBlockedCountFromHost(sourceUrl: self.url)
        onStateUpdated?(self)
    }

    fileprivate func handleAddressChange(_ newUrl: String) {
        let trimmed = newUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if isInternalPage && !isNavigatingToExternalURL {
            return
        }
        let originChanged = Self.hasDifferentOrigin(url, trimmed)
        let nextShieldMode = originChanged ? coreService.getShieldMode(origin: AddressBarInputResolver.origin(for: trimmed)) : shieldMode
        let nextTitle: String
        if title.isEmpty || title == "New Tab" || title == "新分頁" {
            nextTitle = AddressBarInputResolver.displayTitle(for: trimmed)
        } else {
            nextTitle = title
        }
        if url == trimmed && shieldMode == nextShieldMode && title == nextTitle {
            return
        }
        if originChanged {
            faviconURL = nil
            hasResolvedFaviconForCurrentNavigation = false
        }
        url = trimmed
        shieldMode = nextShieldMode
        title = nextTitle
        onStateUpdated?(self)
    }

    fileprivate func handleTitleChange(_ newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if isInternalPage && !isNavigatingToExternalURL {
            return
        }
        guard title != trimmed else { return }
        title = trimmed
        onStateUpdated?(self)
    }

    fileprivate func handleLoadingStateChange(isLoading: Bool, canGoBack: Bool, canGoForward: Bool) {
        if isInternalPage && !isNavigatingToExternalURL {
            return
        }
        let nextCanGoBack = canGoBack || !internalBackStack.isEmpty
        let nextCanGoForward = canGoForward || !internalForwardStack.isEmpty
        if self.isLoading == isLoading
            && self.canGoBack == nextCanGoBack
            && self.canGoForward == nextCanGoForward
        {
            return
        }
        self.isLoading = isLoading
        self.canGoBack = nextCanGoBack
        self.canGoForward = nextCanGoForward
        onStateUpdated?(self)
    }

    fileprivate func handleFaviconURLChange(_ newFaviconUrl: String) {
        if isInternalPage && !isNavigatingToExternalURL {
            return
        }
        let trimmed = newFaviconUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextFavicon: String? = trimmed.isEmpty ? nil : trimmed
        let nextResolved = !trimmed.isEmpty
        if faviconURL == nextFavicon && hasResolvedFaviconForCurrentNavigation == nextResolved {
            return
        }
        faviconURL = nextFavicon
        hasResolvedFaviconForCurrentNavigation = nextResolved
        onStateUpdated?(self)
    }

    fileprivate func handleBeforePopup(_ targetUrl: String) {
        let trimmed = targetUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onPopupRequested?(self, trimmed)
    }

    fileprivate func handleContextMenu(menuToken: UInt64, payloadJSON: String) {
        guard let handler = onContextMenuRequested else {
            prism_cef_context_menu_cancel(menuToken)
            return
        }
        handler(self, menuToken, payloadJSON)
    }

    private func syncNavigationMetadataFromHost(
        coreService: PrismCoreService,
        previousURL: String? = nil
    ) {
        guard let handle = cefHost else { return }
        if isInternalPage {
            faviconURL = nil
            hasResolvedFaviconForCurrentNavigation = false
            shieldMode = .standard
            canGoBack = !internalBackStack.isEmpty || prism_cef_host_can_go_back(handle)
            canGoForward = !internalForwardStack.isEmpty
            zoomLevel = prism_cef_host_get_zoom_level(handle)
            return
        }
        let urlBeforeSync = previousURL ?? url
        let hostURL = Self.readHostURL(handle)
        if !hostURL.isEmpty && hostURL.caseInsensitiveCompare(AddressBarInputResolver.blankURL) != .orderedSame {
            url = hostURL
        } else if url.isEmpty && !hostURL.isEmpty {
            url = hostURL
        }
        let originChanged = Self.hasDifferentOrigin(urlBeforeSync, url)
        let hostTitle = Self.readHostTitle(handle)
        title = hostTitle.isEmpty ? AddressBarInputResolver.displayTitle(for: url) : hostTitle
        let hostFavicon = Self.readHostFaviconURL(handle)
        if !hostFavicon.isEmpty {
            faviconURL = hostFavicon
            hasResolvedFaviconForCurrentNavigation = true
        } else if originChanged {
            faviconURL = nil
            hasResolvedFaviconForCurrentNavigation = false
        }
        canGoBack = prism_cef_host_can_go_back(handle) || !internalBackStack.isEmpty
        canGoForward = prism_cef_host_can_go_forward(handle) || !internalForwardStack.isEmpty
        zoomLevel = prism_cef_host_get_zoom_level(handle)
        shieldMode = coreService.getShieldMode(origin: currentOrigin)
        _ = syncBlockedCountFromHost(sourceUrl: self.url)
    }

    /// Reconciles `blockedCount` idempotently against the current CefBridge host's atomic counter,
    /// eliminating any double-counting race between live CEF IO threads and main-thread calls while
    /// preserving cumulative counts across hibernation wakes (where new hosts restart at 0).
    @discardableResult
    private func syncBlockedCountFromHost(sourceUrl: String? = nil) -> Bool {
        guard let handle = cefHost else { return false }
        let hostBlocked = Int(prism_cef_host_get_blocked_request_count(handle))
        let delta = hostBlocked - lastHostBlockedCount
        guard delta > 0 else { return false }
        lastHostBlockedCount = hostBlocked
        blockedCount += delta
        let originSource = (sourceUrl?.isEmpty == false) ? sourceUrl! : self.url
        let origin = AddressBarInputResolver.origin(for: originSource)
        onSiteBlockedHit?(self, origin, delta)
        return true
    }

    private static func readHostURL(_ handle: OpaquePointer?) -> String {
        guard let handle else { return "" }
        var buffer = [CChar](repeating: 0, count: Int(PRISM_CEF_MAX_URL_LEN))
        let count = prism_cef_host_copy_current_url(handle, &buffer, buffer.count)
        guard count > 0 else { return "" }
        return buffer.withUnsafeBufferPointer { ptr in
            String(cString: ptr.baseAddress!)
        }
    }

    private static func readHostTitle(_ handle: OpaquePointer?) -> String {
        guard let handle else { return "" }
        var buffer = [CChar](repeating: 0, count: Int(PRISM_CEF_MAX_TITLE_LEN))
        let count = prism_cef_host_copy_current_title(handle, &buffer, buffer.count)
        guard count > 0 else { return "" }
        return buffer.withUnsafeBufferPointer { ptr in
            String(cString: ptr.baseAddress!)
        }
    }

    private static func readHostFaviconURL(_ handle: OpaquePointer?) -> String {
        guard let handle else { return "" }
        var buffer = [CChar](repeating: 0, count: Int(PRISM_CEF_MAX_URL_LEN))
        let count = prism_cef_host_copy_favicon_url(handle, &buffer, buffer.count)
        guard count > 0 else { return "" }
        return buffer.withUnsafeBufferPointer { ptr in
            String(cString: ptr.baseAddress!)
        }
    }
}

/// Thread-safe relay routing synchronous C callbacks safely back onto `@MainActor TabItem`.
private final class MainActorTabCallbackRelay: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<WeakTabBox>(initialState: WeakTabBox(tab: nil))

    private struct WeakTabBox {
        weak var tab: TabItem?
        var pendingBlockedHitSourceURL: String?
        var blockedHitFlushScheduled: Bool = false
    }

    @MainActor
    func attach(_ tab: TabItem) {
        lock.withLock { $0.tab = tab }
    }

    func notifyBlockedHit(sourceUrl: String) {
        // Coalesce bursts of subresource ad-block callbacks (often 20-80 per page load) into a single
        // main-thread reconciliation pass instead of flooding `tabManager(_:didUpdateTab:)`.
        let shouldSchedule: Bool = lock.withLock { box in
            box.pendingBlockedHitSourceURL = sourceUrl
            if box.blockedHitFlushScheduled {
                return false
            }
            box.blockedHitFlushScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        DispatchQueue.main.async { [self] in
            let (tab, latestSource): (TabItem?, String) = self.lock.withLock { box in
                let src = box.pendingBlockedHitSourceURL ?? ""
                box.pendingBlockedHitSourceURL = nil
                box.blockedHitFlushScheduled = false
                return (box.tab, src)
            }
            MainActor.assumeIsolated {
                tab?.recordBlockedHit(sourceUrl: latestSource)
            }
        }
    }

    func notifyLoadEnd(pageUrl: String, statusCode: Int32) {
        dispatchToMain { tab in
            tab.handleLoadEnd(pageUrl: pageUrl, statusCode: statusCode)
        }
    }

    func notifyAddressChange(_ url: String) {
        dispatchToMain { tab in
            tab.handleAddressChange(url)
        }
    }

    func notifyTitleChange(_ title: String) {
        dispatchToMain { tab in
            tab.handleTitleChange(title)
        }
    }

    func notifyLoadingStateChange(isLoading: Bool, canGoBack: Bool, canGoForward: Bool) {
        dispatchToMain { tab in
            tab.handleLoadingStateChange(
                isLoading: isLoading,
                canGoBack: canGoBack,
                canGoForward: canGoForward
            )
        }
    }

    func notifyFaviconURLChange(_ faviconUrl: String) {
        dispatchToMain { tab in
            tab.handleFaviconURLChange(faviconUrl)
        }
    }

    func notifyBeforePopup(_ targetUrl: String) {
        dispatchToMain { tab in
            tab.handleBeforePopup(targetUrl)
        }
    }

    func notifyContextMenu(menuToken: UInt64, payloadJSON: String) {
        let run: @MainActor () -> Void = { [self] in
            if let tab = self.lock.withLock({ $0.tab }) {
                tab.handleContextMenu(menuToken: menuToken, payloadJSON: payloadJSON)
            } else {
                prism_cef_context_menu_cancel(menuToken)
            }
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                run()
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    run()
                }
            }
        }
    }

    private func dispatchToMain(_ action: @escaping @MainActor @Sendable (TabItem) -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                if let tab = lock.withLock({ $0.tab }) {
                    action(tab)
                }
            }
        } else {
            DispatchQueue.main.async { [self] in
                MainActor.assumeIsolated {
                    if let tab = self.lock.withLock({ $0.tab }) {
                        action(tab)
                    }
                }
            }
        }
    }
}
