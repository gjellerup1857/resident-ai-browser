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

/// Non-isolated lifecycle owner guaranteeing deterministic teardown of `PrismCefHostHandle`
/// and retained C callback contexts even if a `TabItem` is deallocated from any thread.
public final class CefHostBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: OpaquePointer?
    private var interceptorCtx: UnsafeMutableRawPointer?
    private var loadEndCtx: UnsafeMutableRawPointer?

    init(
        handle: OpaquePointer,
        interceptorCtx: UnsafeMutableRawPointer,
        loadEndCtx: UnsafeMutableRawPointer
    ) {
        self.handle = handle
        self.interceptorCtx = interceptorCtx
        self.loadEndCtx = loadEndCtx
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
        handle = nil
        interceptorCtx = nil
        loadEndCtx = nil
        lock.unlock()

        if let releasedHandle {
            prism_cef_host_register_request_interceptor(releasedHandle, nil, nil)
            prism_cef_host_register_load_end_callback(releasedHandle, nil, nil)
            prism_cef_host_destroy(releasedHandle)
        }
        if let releasedInterceptor {
            Unmanaged<CefInterceptorContext>.fromOpaque(releasedInterceptor).release()
        }
        if let releasedLoadEnd {
            Unmanaged<CefLoadEndContext>.fromOpaque(releasedLoadEnd).release()
        }
    }

    deinit {
        teardown()
    }
}

/// Represents a single isolated browser tab backed by its own `PrismCefHostHandle` and native `NSView`,
/// with full support for stateful hibernation (physical CEF teardown) and `< 300ms` fast wake.
@MainActor
public final class TabItem: Identifiable, HibernatableTab {
    public let id: UUID
    public let targetID: String
    public private(set) var title: String
    public private(set) var url: String
    public private(set) var isLoading: Bool
    public private(set) var canGoBack: Bool
    public private(set) var canGoForward: Bool
    public private(set) var blockedCount: Int
    public private(set) var loadEndCount: Int = 0
    public var shieldMode: ShieldMode

    /// Whether this tab is currently hibernated with its `PrismCefHostHandle` physically destroyed.
    public private(set) var isHibernated: Bool = false
    /// Timestamp of the tab's most recent active interaction (used for 15-min idle & LRU eviction).
    public var lastActiveAt: Date
    /// Most recent non-sensitive hibernation snapshot while hibernated (`nil` when live).
    public private(set) var hibernatedRecord: HibernatedTabRecord?

    /// Backing C/ObjC++ CEF host box exposing the underlying `OpaquePointer` (`PrismCefHostHandle *`).
    public private(set) var cefHostBox: CefHostBox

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

    public var isTornDown: Bool {
        cefHostBox.isTornDown
    }

    var onStateUpdated: ((TabItem) -> Void)?
    var onSiteBlockedHit: ((TabItem, String, Int) -> Void)?

    public init(
        id: UUID = UUID(),
        initialURL: String = AddressBarInputResolver.defaultHomeURL,
        coreService: PrismCoreService,
        initialSize: CGSize = CGSize(width: 1200, height: 800),
        createdAt: Date = Date()
    ) {
        let resolvedURL = AddressBarInputResolver.resolve(initialURL)
        let origin = AddressBarInputResolver.origin(for: resolvedURL)
        let targetID = "tab-\(id.uuidString.lowercased())"

        self.id = id
        self.targetID = targetID
        self.url = resolvedURL
        self.title = AddressBarInputResolver.displayTitle(for: resolvedURL)
        self.isLoading = false
        self.canGoBack = false
        self.canGoForward = false
        self.blockedCount = 0
        self.shieldMode = coreService.getShieldMode(origin: origin)
        self.lastActiveAt = createdAt
        self.coreService = coreService
        self.initialSize = initialSize

        let relay = MainActorTabCallbackRelay()
        self.callbackRelay = relay
        self.cefHostBox = Self.allocateCefHostBox(
            targetID: targetID,
            initialURL: resolvedURL,
            initialSize: initialSize,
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
        // Preserve `onStateUpdated` and `onSiteBlockedHit` so the tab seamlessly resumes after wake.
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
        // Ensure any prior handle is cleanly released before allocating a fresh host.
        cefHostBox.teardown()

        let resolvedURL = AddressBarInputResolver.resolve(record.url)
        let rebuiltBox = Self.allocateCefHostBox(
            targetID: targetID,
            initialURL: resolvedURL,
            initialSize: initialSize,
            coreService: coreService,
            callbackRelay: callbackRelay
        )
        cefHostBox = rebuiltBox
        callbackRelay.attach(self)

        if let handle = rebuiltBox.rawHandle {
            if !record.title.isEmpty {
                record.title.withCString { titlePtr in
                    prism_cef_host_set_title(handle, titlePtr)
                }
            }
            prism_cef_host_set_scroll_offset(handle, record.scrollX, record.scrollY)
            let safeFormJson = HibernationFormSanitizer.sanitize(record.nonSensitiveFormJson)
            safeFormJson.withCString { formPtr in
                prism_cef_host_set_form_state_json(handle, formPtr)
            }
            prism_cef_host_refresh_view_display(handle)
        }

        url = resolvedURL
        title = record.title.isEmpty ? AddressBarInputResolver.displayTitle(for: resolvedURL) : record.title
        isHibernated = false
        isLoading = false
        hibernatedRecord = nil
        lastActiveAt = Date()
        syncNavigationMetadataFromHost(coreService: coreService)
        onStateUpdated?(self)
    }

    // MARK: - Navigation & Shields

    @discardableResult
    public func navigate(to rawInput: String, coreService: PrismCoreService) -> Bool {
        guard let handle = cefHost else { return false }
        let resolvedURL = AddressBarInputResolver.resolve(rawInput)
        isLoading = true
        lastActiveAt = Date()

        let accepted = resolvedURL.withCString { cUrl in
            prism_cef_host_navigate(handle, cUrl)
        }

        if accepted {
            // Do NOT fabricate a second `OnLoadEnd` here: `CefBridge` dispatches `OnLoadEnd`
            // synchronously in bridge-host mode and asynchronously from `CefLoadHandler::OnLoadEnd`
            // when linked against live CEF (`PRISM_HAS_CEF=1`).
            syncNavigationMetadataFromHost(coreService: coreService)
        } else {
            isLoading = false
            syncBlockedCountFromHost(sourceUrl: resolvedURL)
        }

        prism_cef_host_refresh_view_display(handle)
        onStateUpdated?(self)
        return accepted
    }

    @discardableResult
    public func goBack(coreService: PrismCoreService) -> Bool {
        guard let handle = cefHost, prism_cef_host_go_back(handle) else { return false }
        lastActiveAt = Date()
        syncNavigationMetadataFromHost(coreService: coreService)
        prism_cef_host_refresh_view_display(handle)
        onStateUpdated?(self)
        return true
    }

    @discardableResult
    public func goForward(coreService: PrismCoreService) -> Bool {
        guard let handle = cefHost, prism_cef_host_go_forward(handle) else { return false }
        lastActiveAt = Date()
        syncNavigationMetadataFromHost(coreService: coreService)
        prism_cef_host_refresh_view_display(handle)
        onStateUpdated?(self)
        return true
    }

    @discardableResult
    public func reload(coreService: PrismCoreService) -> Bool {
        guard let handle = cefHost else { return false }
        isLoading = true
        lastActiveAt = Date()
        let reloaded = prism_cef_host_reload(handle)
        if reloaded {
            // `isLoading` is cleared by `handleLoadEnd` when `CefBridge` delivers `OnLoadEnd`.
            syncNavigationMetadataFromHost(coreService: coreService)
        } else {
            isLoading = false
            syncBlockedCountFromHost(sourceUrl: self.url)
        }
        prism_cef_host_refresh_view_display(handle)
        onStateUpdated?(self)
        return reloaded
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

    public func teardown() {
        onStateUpdated = nil
        onSiteBlockedHit = nil
        hibernatedRecord = nil
        cefHostBox.teardown()
    }

    // MARK: - Internal Callback & Host Sync

    private static func allocateCefHostBox(
        targetID: String,
        initialURL: String,
        initialSize: CGSize,
        coreService: PrismCoreService,
        callbackRelay: MainActorTabCallbackRelay
    ) -> CefHostBox {
        let createdHandle: OpaquePointer? = targetID.withCString { tid in
            initialURL.withCString { urlCStr in
                let config = PrismCefHostConfig(
                    target_kind: .mainTab,
                    target_id: tid,
                    initial_url: urlCStr,
                    width: Double(initialSize.width),
                    height: Double(initialSize.height)
                )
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

        return CefHostBox(
            handle: handle,
            interceptorCtx: interceptorPtr,
            loadEndCtx: loadEndPtr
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
        isLoading = false
        loadEndCount += 1
        if !pageUrl.isEmpty {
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

    private func syncNavigationMetadataFromHost(coreService: PrismCoreService) {
        guard let handle = cefHost else { return }
        let hostURL = Self.readHostURL(handle)
        if !hostURL.isEmpty {
            url = hostURL
        }
        let hostTitle = Self.readHostTitle(handle)
        title = hostTitle.isEmpty ? AddressBarInputResolver.displayTitle(for: url) : hostTitle
        canGoBack = prism_cef_host_can_go_back(handle)
        canGoForward = prism_cef_host_can_go_forward(handle)
        shieldMode = coreService.getShieldMode(origin: currentOrigin)
        _ = syncBlockedCountFromHost(sourceUrl: self.url)
    }

    /// Reconciles `blockedCount` idempotently against CefBridge's atomic counter,
    /// eliminating any double-counting race between live CEF IO threads and main-thread calls.
    @discardableResult
    private func syncBlockedCountFromHost(sourceUrl: String? = nil) -> Bool {
        guard let handle = cefHost else { return false }
        let hostBlocked = Int(prism_cef_host_get_blocked_request_count(handle))
        let delta = hostBlocked - blockedCount
        guard delta > 0 else { return false }
        blockedCount = hostBlocked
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
}

/// Thread-safe relay routing synchronous C callbacks safely back onto `@MainActor TabItem`.
private final class MainActorTabCallbackRelay: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<WeakTabBox>(initialState: WeakTabBox(tab: nil))

    private struct WeakTabBox {
        weak var tab: TabItem?
    }

    @MainActor
    func attach(_ tab: TabItem) {
        lock.withLock { $0.tab = tab }
    }

    func notifyBlockedHit(sourceUrl: String) {
        // Always schedule idempotent reconciliation after CefBridge increments its atomic counter.
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolated {
                let tab = self.lock.withLock { $0.tab }
                tab?.recordBlockedHit(sourceUrl: sourceUrl)
            }
        }
    }

    func notifyLoadEnd(pageUrl: String, statusCode: Int32) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                let tab = lock.withLock { $0.tab }
                tab?.handleLoadEnd(pageUrl: pageUrl, statusCode: statusCode)
            }
        } else {
            DispatchQueue.main.async { [self] in
                MainActor.assumeIsolated {
                    let tab = self.lock.withLock { $0.tab }
                    tab?.handleLoadEnd(pageUrl: pageUrl, statusCode: statusCode)
                }
            }
        }
    }
}
