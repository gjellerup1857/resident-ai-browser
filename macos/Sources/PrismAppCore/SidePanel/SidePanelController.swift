import AppKit
import CefBridge
import Foundation
import os
import PrismCoreService

// ============================================================================
// Project Prism for macOS — Native Side Panel Controller (`@sidepanel`)
// ============================================================================
// Manages an isolated `PrismCefHostHandle` (`target_kind = .sidePanel`,
// `target_id = "@sidepanel"`), synchronous `OnBeforeResourceLoad` Prism Shields
// interception, physical teardown on close/disable (zero retained RAM),
// Rust `PrismCoreService.controlSidepanel` synchronization, Ora AI custom slot
// switching, `+` active-tab pinning with persistence, `>` vs `X` (reset-to-Google)
// lifecycle semantics, and dual macOS Window + YouTube Video full-screen auto-hide.

private final class SidePanelInterceptorContext: Sendable {
    let coreService: PrismCoreService
    let onBlockedHit: @Sendable (String) -> Void

    init(coreService: PrismCoreService, onBlockedHit: @escaping @Sendable (String) -> Void) {
        self.coreService = coreService
        self.onBlockedHit = onBlockedHit
    }
}

private let sidePanelCefRequestInterceptor: PrismRequestInterceptorCallback = {
    requestUrlPtr, sourceUrlPtr, resourceTypePtr, rawContext in
    guard let rawContext else {
        return prism_cef_make_network_decision(false, nil, nil)
    }

    let box = Unmanaged<SidePanelInterceptorContext>.fromOpaque(rawContext).takeUnretainedValue()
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

private final class SidePanelLoadEndContext: Sendable {
    let onLoadEnd: @Sendable (String, Int32) -> Void

    init(onLoadEnd: @escaping @Sendable (String, Int32) -> Void) {
        self.onLoadEnd = onLoadEnd
    }
}

private let sidePanelCefLoadEndCallback: PrismLoadEndCallback = {
    _, pageUrlPtr, statusCode, rawContext in
    guard let rawContext else { return }
    let box = Unmanaged<SidePanelLoadEndContext>.fromOpaque(rawContext).takeUnretainedValue()
    let pageUrl = String(cString: pageUrlPtr)
    box.onLoadEnd(pageUrl, statusCode)
}

/// Non-isolated lifecycle owner guaranteeing physical teardown (`prism_cef_host_teardown_webcontents`
/// + `prism_cef_host_destroy`) and release of C callback contexts from any thread.
private final class SidePanelCefHostBox: @unchecked Sendable {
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

    var rawHandle: OpaquePointer? {
        lock.lock()
        defer { lock.unlock() }
        return handle
    }

    var isLive: Bool {
        lock.lock()
        let current = handle
        lock.unlock()
        guard let current else { return false }
        return !prism_cef_host_is_torn_down(current)
    }

    /// Physically tears down WebContents and destroys the `PrismCefHostHandle` so RAM drops immediately.
    func physicalTeardownAndDestroy() {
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
            _ = prism_cef_host_teardown_webcontents(releasedHandle, nil)
            prism_cef_host_destroy(releasedHandle)
        }
        if let releasedInterceptor {
            Unmanaged<SidePanelInterceptorContext>.fromOpaque(releasedInterceptor).release()
        }
        if let releasedLoadEnd {
            Unmanaged<SidePanelLoadEndContext>.fromOpaque(releasedLoadEnd).release()
        }
    }

    deinit {
        physicalTeardownAndDestroy()
    }
}

/// Thread-safe relay routing C `CefBridge` callbacks safely back onto `@MainActor SidePanelController`.
private final class SidePanelCallbackRelay: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<WeakBox>(initialState: WeakBox(controller: nil))

    private struct WeakBox {
        weak var controller: SidePanelController?
    }

    @MainActor
    func attach(_ controller: SidePanelController) {
        lock.withLock { $0.controller = controller }
    }

    func notifyBlockedHit(sourceUrl: String) {
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolated {
                let controller = self.lock.withLock { $0.controller }
                controller?.recordBlockedHitFromHost()
            }
        }
    }

    func notifyLoadEnd(pageUrl: String, statusCode: Int32) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                let controller = lock.withLock { $0.controller }
                controller?.handleLoadEndFromHost(pageUrl: pageUrl, statusCode: statusCode)
            }
        } else {
            DispatchQueue.main.async { [self] in
                MainActor.assumeIsolated {
                    let controller = self.lock.withLock { $0.controller }
                    controller?.handleLoadEndFromHost(pageUrl: pageUrl, statusCode: statusCode)
                }
            }
        }
    }
}

/// Non-isolated owner guaranteeing `NotificationCenter` observers are deregistered
/// even if `SidePanelController` is deallocated without calling `teardown()`.
private final class SidePanelObserverBox: @unchecked Sendable {
    private let lock = NSLock()
    private let center: NotificationCenter
    private var tokens: [NSObjectProtocol] = []

    init(center: NotificationCenter) {
        self.center = center
    }

    func store(_ token: NSObjectProtocol) {
        lock.lock()
        tokens.append(token)
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        let toRemove = tokens
        tokens.removeAll()
        lock.unlock()

        for token in toRemove {
            center.removeObserver(token)
        }
    }

    deinit {
        removeAll()
    }
}

/// Coordinates the macOS Native 44px Side Panel Rail (`@sidepanel`), owning its independent
/// `PrismCefHostHandle` lifecycle, Rust `PrismCoreService` synchronization, AI Read gating,
/// Ora AI custom view slot, pinned shortcut persistence, `>` vs `X` reset semantics,
/// and full-screen auto-hide behavior.
@MainActor
public final class SidePanelController: SidePanelSlotProviding, SidePanelRailViewDelegate {
    public let coreService: PrismCoreService
    public let railView: SidePanelRailView

    private let notificationCenter: NotificationCenter
    private let observerBox: SidePanelObserverBox
    private let pinnedAppsStore: UserDefaults?
    private let pinnedAppsStorageKey: String

    private var cefHostBox: SidePanelCefHostBox?
    private var modeBeforeCollapse: SidePanelLayoutMode = .expanded
    private var lastNonDisabledMode: SidePanelLayoutMode = .expanded
    private var isValidatingHistoryNavigation = false

    /// Authoritative immutable state snapshot for the Side Panel Rail.
    public private(set) var state: SidePanelState
    /// Most recent Rust `PrismError` raised during side-panel navigation or control.
    public private(set) var lastNavigationError: PrismError?
    /// Most recent citation excerpt highlighted in `@sidepanel` (for `@agent-ui` citation jump).
    public private(set) var lastHighlightedExcerpt: String?

    /// Invoked whenever `state` mutates so `BrowserWindowController` or tests can observe updates.
    public var onStateChanged: ((SidePanelState) -> Void)?
    /// Invoked when the user presses `Esc` inside the side panel.
    public var onEmergencyCancelAgent: (() -> Void)?
    /// Invoked when `@agent-ui` requests highlighting a cited excerpt inside `@sidepanel`.
    public var onHighlightExcerpt: ((String) -> Void)?
    /// Optional integration hook invoked when the user clicks `+` to pin the active main browser tab.
    public var onAddActiveMainTabToPanel: (() -> Void)?
    /// Optional pull-based provider used when `+` is clicked and `onAddActiveMainTabToPanel` is `nil`.
    public var activeMainTabProvider: (() -> SidePanelMainTabSnapshot?)?
    /// Optional integration hook invoked when the user selects the Ora AI entry button on the 44px rail.
    public var onSelectOraAI: (() -> Void)?
    /// Optional integration hook invoked when the user selects the independent Multi-AI Relay entry button on the 44px rail.
    public var onSelectMultiAiRelay: (() -> Void)?
    /// Optional integration hook invoked when the user clicks the MCP Bridge button on the 44px rail.
    public var onClickMcpBridgeButton: ((NSView) -> Void)?

    // MARK: - SidePanelSlotProviding

    public var containerView: NSView {
        railView
    }

    public var isVisible: Bool {
        state.isVisuallyVisible
    }

    public func setVisible(_ visible: Bool, animated: Bool) {
        if visible {
            if !state.isFeatureEnabled {
                state.isFeatureEnabled = true
            }
            let targetMode: SidePanelLayoutMode
            if lastNonDisabledMode == .disabled || lastNonDisabledMode == .collapsedEdge {
                targetMode = .expanded
            } else {
                targetMode = lastNonDisabledMode
            }
            if state.shouldResetToGoogleOnNextOpen && targetMode == .expanded {
                _ = try? open(
                    url: SidePanelMetrics.resetToGoogleURL,
                    layoutMode: .expanded,
                    aiReadEnabled: state.isAiReadEnabled,
                    animated: animated
                )
            } else if state.activeContentKind == .oraAI || state.activeContentKind == .multiAiRelay {
                _ = setLayoutMode(targetMode, animated: animated)
            } else if !hasLiveWebContents {
                _ = try? open(
                    url: state.currentUrl ?? defaultOpenURL(),
                    layoutMode: targetMode,
                    aiReadEnabled: state.isAiReadEnabled,
                    animated: animated
                )
            } else {
                _ = setLayoutMode(targetMode, animated: animated)
            }
        } else {
            close(animated: animated)
        }
    }

    // MARK: - Read-Only Accessors for `@agent-ui` (`DualTargetCdpBridge`) & `@hibernation`

    public var targetID: String {
        SidePanelMetrics.targetID
    }

    /// Active independent `PrismCefHostHandle *` (`target_kind == .sidePanel`), or `nil` when closed.
    public var cefHostHandle: OpaquePointer? {
        cefHostBox?.rawHandle
    }

    /// Native AppKit `NSView` owned by `@sidepanel`'s isolated `PrismCefHostHandle`, or `nil` when closed.
    public var hostView: NSView? {
        guard let handle = cefHostHandle else { return nil }
        return prism_cef_host_get_view(handle)
    }

    /// Currently mounted custom native panel view (e.g. Ora AI), if any.
    public var customPanelView: NSView? {
        railView.mountedCustomPanelView
    }

    /// Currently mounted Multi-AI Relay sidebar panel view, if any.
    public var relayPanelView: NSView? {
        railView.mountedRelayPanelView
    }

    public var currentUrl: String? {
        state.currentUrl
    }

    public var currentTitle: String {
        state.currentTitle
    }

    public var isAiReadEnabled: Bool {
        state.isAiReadEnabled
    }

    public var hasLiveWebContents: Bool {
        cefHostBox?.isLive ?? false
    }

    public var isFeatureEnabled: Bool {
        state.isFeatureEnabled
    }

    public var layoutMode: SidePanelLayoutMode {
        state.layoutMode
    }

    public var contentWidth: CGFloat {
        state.contentWidth
    }

    public var blockedRequestCount: Int {
        state.blockedRequestCount
    }

    public var isAutoHiddenForFullScreen: Bool {
        state.isAutoHiddenForFullScreen
    }

    public var pinnedApps: [SidePanelPinnedApp] {
        state.pinnedApps
    }

    public var activeContentKind: SidePanelContentKind {
        state.activeContentKind
    }

    public var shouldResetToGoogleOnNextOpen: Bool {
        state.shouldResetToGoogleOnNextOpen
    }

    // MARK: - Initialization

    public init(
        coreService: PrismCoreService,
        isFeatureEnabled: Bool = true,
        initialLayoutMode: SidePanelLayoutMode = .disabled,
        initialAiReadEnabled: Bool = true,
        contentWidth: CGFloat = SidePanelMetrics.defaultContentWidth,
        pinnedApps: [SidePanelPinnedApp]? = nil,
        notificationCenter: NotificationCenter = .default,
        pinnedAppsStore: UserDefaults? = .standard,
        pinnedAppsStorageKey: String = SidePanelPinnedAppsPersistence.defaultStorageKey,
        faviconCache: FaviconCache = .shared
    ) {
        self.coreService = coreService
        self.railView = SidePanelRailView(faviconCache: faviconCache)
        self.notificationCenter = notificationCenter
        self.observerBox = SidePanelObserverBox(center: notificationCenter)

        // Respect explicit `nil` and custom test suites; avoid polluting `.standard` for ephemeral `:memory:` cores.
        let effectiveStore: UserDefaults?
        if let pinnedAppsStore {
            if pinnedAppsStore === UserDefaults.standard
                && (coreService.dataDirectoryPath == ":memory:" || coreService.dataDirectoryPath.isEmpty)
            {
                effectiveStore = nil
            } else {
                effectiveStore = pinnedAppsStore
            }
        } else {
            effectiveStore = nil
        }
        self.pinnedAppsStore = effectiveStore
        self.pinnedAppsStorageKey = pinnedAppsStorageKey

        let resolvedPinnedApps: [SidePanelPinnedApp]
        if let explicitApps = pinnedApps {
            resolvedPinnedApps = explicitApps
        } else if let persisted = SidePanelPinnedAppsPersistence.load(from: effectiveStore, key: pinnedAppsStorageKey) {
            resolvedPinnedApps = persisted
        } else {
            resolvedPinnedApps = SidePanelPinnedApp.defaultBuiltInApps
        }

        self.state = SidePanelState(
            isFeatureEnabled: isFeatureEnabled,
            layoutMode: .disabled,
            contentWidth: SidePanelMetrics.clampedContentWidth(contentWidth),
            isWindowFullScreen: false,
            isVideoFullScreen: false,
            currentUrl: nil,
            currentTitle: "Side Panel",
            isAiReadEnabled: initialAiReadEnabled,
            hasLiveWebContents: false,
            activePinnedAppID: nil,
            pinnedApps: resolvedPinnedApps,
            blockedRequestCount: 0,
            canGoBack: false,
            canGoForward: false,
            isLoading: false,
            lastNavigationErrorMessage: nil,
            activeContentKind: .web,
            shouldResetToGoogleOnNextOpen: false
        )

        self.railView.delegate = self
        self.railView.apply(self.state, animated: false)
        subscribeToPreferenceBroadcasts()

        if isFeatureEnabled && initialLayoutMode != .disabled {
            _ = try? open(
                url: resolvedPinnedApps.first?.url ?? SidePanelMetrics.defaultInitialURL,
                layoutMode: initialLayoutMode,
                aiReadEnabled: initialAiReadEnabled,
                animated: false
            )
        }
    }

    // MARK: - Feature Toggle ("Settings -> Appearance & Side Panel")

    /// One-click master toggle for the Native Side Panel Rail feature.
    /// Disabling immediately invokes physical teardown (`prism_cef_host_teardown_webcontents` +
    /// `prism_cef_host_destroy`) so zero extra RAM is retained.
    @discardableResult
    public func setFeatureEnabled(
        _ enabled: Bool,
        openLayoutMode: SidePanelLayoutMode = .railOnly,
        animated: Bool = false
    ) -> Bool {
        if !enabled {
            state.isFeatureEnabled = false
            performPhysicalTeardown(animated: animated, preserveResetFlag: false)
            return true
        }

        state.isFeatureEnabled = true
        if openLayoutMode != .disabled && !hasLiveWebContents {
            do {
                _ = try open(
                    url: state.shouldResetToGoogleOnNextOpen
                        ? SidePanelMetrics.resetToGoogleURL
                        : (state.currentUrl ?? defaultOpenURL()),
                    layoutMode: openLayoutMode,
                    aiReadEnabled: state.isAiReadEnabled,
                    animated: animated
                )
                return true
            } catch {
                commitState(animated: animated)
                return false
            }
        }

        commitState(animated: animated)
        return true
    }

    // MARK: - Custom Native Panel Slot (Ora AI)

    /// Mounts or clears a custom native `NSView` (such as `OraAISidebarView`) inside the Side Panel's
    /// opaque custom slot without disturbing the independent CEF webpage view.
    public func setCustomPanelView(_ view: NSView?) {
        railView.setCustomPanelView(view)
    }

    /// Expands the Side Panel and switches the content pane to the native Ora AI slot.
    /// Does not unnecessarily allocate an extra CEF host if none is running.
    public func showOraAIPanel(animated: Bool = false) {
        state.isFeatureEnabled = true
        state.shouldResetToGoogleOnNextOpen = false
        state.activeContentKind = .oraAI
        state.activePinnedAppID = nil
        state.layoutMode = .expanded
        lastNonDisabledMode = .expanded
        modeBeforeCollapse = .expanded
        clearNavigationError()
        onSelectOraAI?()
        commitState(animated: animated)
    }

    /// Toggles the native Ora AI panel between expanded and collapsed 44px rail.
    public func toggleOraAIPanel(animated: Bool = false) {
        if state.layoutMode == .expanded && state.activeContentKind == .oraAI {
            _ = setLayoutMode(.railOnly, animated: animated)
        } else {
            showOraAIPanel(animated: animated)
        }
    }

    // MARK: - Independent Multi-AI Tab Relay Sidebar Slot (Option B)

    /// Mounts or clears the native `MultiAiRelayHostingView` inside the dedicated relay slot
    /// without disturbing Ora AI or the independent CEF webpage view.
    public func setRelayPanelView(_ view: NSView?) {
        railView.setRelayPanelView(view)
    }

    /// Expands the Side Panel and switches the content pane to the independent Multi-AI Tab Relay slot.
    public func showMultiAiRelayPanel(animated: Bool = false) {
        state.isFeatureEnabled = true
        state.shouldResetToGoogleOnNextOpen = false
        state.activeContentKind = .multiAiRelay
        state.activePinnedAppID = nil
        state.layoutMode = .expanded
        lastNonDisabledMode = .expanded
        modeBeforeCollapse = .expanded
        clearNavigationError()
        onSelectMultiAiRelay?()
        commitState(animated: animated)
    }

    /// Toggles the Multi-AI Tab Relay sidebar panel between expanded and collapsed 44px rail.
    public func toggleMultiAiRelayPanel(animated: Bool = false) {
        if state.layoutMode == .expanded && state.activeContentKind == .multiAiRelay {
            _ = setLayoutMode(.railOnly, animated: animated)
        } else {
            showMultiAiRelayPanel(animated: animated)
        }
    }

    /// Updates visual readiness/active status on the 44px rail MCP Bridge button.
    public func updateMcpBridgeStatus(
        isMcpReady: Bool,
        isBridgeActive: Bool,
        isRemoteActive: Bool
    ) {
        railView.updateMcpBridgeStatus(
            isMcpReady: isMcpReady,
            isBridgeActive: isBridgeActive,
            isRemoteActive: isRemoteActive
        )
    }

    /// Switches the expanded content pane back to the isolated CEF webpage view.
    public func showWebPanel(animated: Bool = false) {
        state.activeContentKind = .web
        if state.layoutMode == .expanded && (!hasLiveWebContents || state.shouldResetToGoogleOnNextOpen) {
            _ = try? open(
                url: nil,
                layoutMode: .expanded,
                aiReadEnabled: state.isAiReadEnabled,
                animated: animated
            )
            return
        }
        commitState(animated: animated)
    }

    // MARK: - Lifecycle: Open, Close (Physical Teardown), Reset to Google, and Window Cleanup

    /// Opens the Native Side Panel Rail, allocates an independent `PrismCefHostHandle`
    /// (`target_kind = .sidePanel`, `target_id = "@sidepanel"`), registers synchronous
    /// `OnBeforeResourceLoad` Prism Shields interception, and synchronizes Rust `PrismCoreService`.
    ///
    /// If `url == nil` and `shouldResetToGoogleOnNextOpen == true` (set by the bottom `X` button),
    /// automatically loads `https://www.google.com/` and clears the reset flag.
    @discardableResult
    public func open(
        url: String? = nil,
        layoutMode: SidePanelLayoutMode = .expanded,
        aiReadEnabled: Bool? = nil,
        animated: Bool = false
    ) throws -> SidePanelResult {
        if layoutMode == .disabled {
            close(animated: animated)
            return SidePanelResult(
                isOpen: false,
                currentUrl: nil,
                aiReadEnabled: aiReadEnabled ?? state.isAiReadEnabled
            )
        }

        let rawTargetURL: String
        if let explicitURL = url {
            rawTargetURL = explicitURL
        } else if state.shouldResetToGoogleOnNextOpen {
            rawTargetURL = SidePanelMetrics.resetToGoogleURL
        } else {
            rawTargetURL = state.currentUrl ?? defaultOpenURL()
        }
        let targetURL = AddressBarInputResolver.resolve(rawTargetURL)
        let desiredAiRead = aiReadEnabled ?? state.isAiReadEnabled

        // Gate via Rust PrismEngine FIRST so Zero-AI / Taint rejections never load or leak a CEF host.
        var rustResult: SidePanelResult
        do {
            rustResult = try coreService.controlSidepanel(
                command: .open,
                url: targetURL,
                aiReadEnabled: desiredAiRead
            )
        } catch let prismError as PrismError {
            recordNavigationError(prismError)
            commitState(animated: animated)
            throw prismError
        }

        // Rust's `SidePanelCommand::Open` preserves `sidepanel_ai_read_pref`; synchronize explicitly
        // when the requested AI Read flag differs from Rust's returned state.
        if rustResult.aiReadEnabled != desiredAiRead {
            do {
                rustResult = try coreService.controlSidepanel(
                    command: .toggleAiRead,
                    url: nil,
                    aiReadEnabled: desiredAiRead
                )
            } catch let prismError as PrismError {
                if !hasLiveWebContents {
                    _ = try? coreService.controlSidepanel(command: .close, url: nil, aiReadEnabled: nil)
                }
                recordNavigationError(prismError)
                commitState(animated: animated)
                throw prismError
            }
        }

        let authoritativeURL = rustResult.currentUrl ?? targetURL

        var shieldsBlockedMessage: String?
        if let existingHandle = cefHostHandle, !prism_cef_host_is_torn_down(existingHandle) {
            let currentHostURL = Self.readHostURL(existingHandle)
            if currentHostURL != authoritativeURL {
                let accepted = authoritativeURL.withCString { cUrl in
                    prism_cef_host_navigate(existingHandle, cUrl)
                }
                if !accepted {
                    syncBlockedCountFromHost()
                    shieldsBlockedMessage = "已封鎖資源：\(authoritativeURL)"
                }
                prism_cef_host_refresh_view_display(existingHandle)
            }
            if let existingView = prism_cef_host_get_view(existingHandle) {
                railView.mountWebContentView(existingView)
            }
        } else {
            guard let createdBox = createIsolatedCefHost(initialURL: authoritativeURL) else {
                _ = try? coreService.controlSidepanel(command: .close, url: nil, aiReadEnabled: nil)
                let err = PrismError.InternalError(
                    message: "CefBridge failed to allocate isolated @sidepanel PrismCefHostHandle"
                )
                recordNavigationError(err)
                commitState(animated: animated)
                throw err
            }
            cefHostBox = createdBox
            if let handle = createdBox.rawHandle, let view = prism_cef_host_get_view(handle) {
                railView.mountWebContentView(view)
                prism_cef_host_refresh_view_display(handle)
            }
        }

        clearNavigationError()
        state.lastNavigationErrorMessage = shieldsBlockedMessage
        state.isFeatureEnabled = true
        state.activeContentKind = .web
        state.shouldResetToGoogleOnNextOpen = false
        state.layoutMode = layoutMode
        lastNonDisabledMode = layoutMode
        if layoutMode == .railOnly || layoutMode == .expanded {
            modeBeforeCollapse = layoutMode
        }
        state.isAiReadEnabled = rustResult.aiReadEnabled
        state.hasLiveWebContents = hasLiveWebContents
        state.activePinnedAppID = matchingPinnedAppID(for: authoritativeURL)
        syncNavigationMetadataFromHost(fallbackURL: authoritativeURL)
        commitState(animated: animated)
        return rustResult
    }

    /// Closes the active side-panel webpage/content (bottom `X` button behavior):
    /// physically tears down the current CEF host, clears cached page state, marks
    /// `shouldResetToGoogleOnNextOpen = true`, and collapses the content pane back to the 44px rail.
    /// When reopened (`<` or toolbar toggle), automatically loads `https://www.google.com/`.
    ///
    /// Clicking `X` a second time while already reset in `.railOnly` hides the 44px rail to `0pt`
    /// while preserving `shouldResetToGoogleOnNextOpen = true`.
    public func closeContentAndReset(animated: Bool = false) {
        let alreadyResetInRail = state.layoutMode == .railOnly
            && !hasLiveWebContents
            && state.activeContentKind == .web
            && state.shouldResetToGoogleOnNextOpen

        teardownLiveWebContentsOnly()

        state.currentUrl = nil
        state.currentTitle = "Side Panel"
        state.hasLiveWebContents = false
        state.activePinnedAppID = nil
        state.activeContentKind = .web
        state.blockedRequestCount = 0
        state.canGoBack = false
        state.canGoForward = false
        state.isLoading = false
        state.shouldResetToGoogleOnNextOpen = true
        clearNavigationError()

        if alreadyResetInRail {
            state.layoutMode = .disabled
        } else {
            state.layoutMode = .railOnly
            lastNonDisabledMode = .railOnly
            modeBeforeCollapse = .railOnly
        }
        commitState(animated: animated)
    }

    /// Closes the Side Panel completely (`0pt` width) and physically destroys its independent
    /// `PrismCefHostHandle` (`prism_cef_host_teardown_webcontents` + `prism_cef_host_destroy`)
    /// so zero RAM remains.
    public func close(animated: Bool = false) {
        performPhysicalTeardown(animated: animated, preserveResetFlag: true)
    }

    /// Releases notification observers and physically tears down the Side Panel host when the window closes.
    public func teardown() {
        observerBox.removeAll()
        onStateChanged = nil
        onEmergencyCancelAgent = nil
        onHighlightExcerpt = nil
        onAddActiveMainTabToPanel = nil
        activeMainTabProvider = nil
        onSelectOraAI = nil
        railView.setCustomPanelView(nil)
        performPhysicalTeardown(animated: false, preserveResetFlag: false)
    }

    // MARK: - Layout Mode & Resizing

    /// Transitions between `.disabled` (`0pt`), `.collapsedEdge` / `.hidden` (`0pt`, session preserved),
    /// `.railOnly` (`44pt`), and `.expanded` (`44pt + 280...640pt`).
    @discardableResult
    public func setLayoutMode(_ mode: SidePanelLayoutMode, animated: Bool = false) -> Bool {
        if mode == .disabled {
            close(animated: animated)
            return true
        }

        guard state.isFeatureEnabled else {
            return false
        }

        // Expanding after a bottom `X` close/reset ALWAYS opens Google and clears the reset flag.
        if mode == .expanded && state.shouldResetToGoogleOnNextOpen {
            do {
                _ = try open(
                    url: SidePanelMetrics.resetToGoogleURL,
                    layoutMode: .expanded,
                    aiReadEnabled: state.isAiReadEnabled,
                    animated: animated
                )
                return true
            } catch {
                return false
            }
        }

        // Pure native Ora AI panel can expand/collapse without allocating an extra CEF host.
        if state.activeContentKind == .oraAI {
            if mode == .collapsedEdge && (state.layoutMode == .railOnly || state.layoutMode == .expanded) {
                modeBeforeCollapse = state.layoutMode
            } else if mode == .railOnly || mode == .expanded {
                modeBeforeCollapse = mode
            }
            state.layoutMode = mode
            lastNonDisabledMode = mode
            commitState(animated: animated)
            return true
        }

        // Staying in `.railOnly` right after `X` reset does not eagerly boot Google until expanded.
        if mode == .railOnly && !hasLiveWebContents && state.shouldResetToGoogleOnNextOpen {
            state.layoutMode = .railOnly
            lastNonDisabledMode = .railOnly
            modeBeforeCollapse = .railOnly
            commitState(animated: animated)
            return true
        }

        if !hasLiveWebContents {
            do {
                _ = try open(
                    url: state.currentUrl ?? defaultOpenURL(),
                    layoutMode: mode,
                    aiReadEnabled: state.isAiReadEnabled,
                    animated: animated
                )
                return true
            } catch {
                return false
            }
        }

        if mode == .collapsedEdge && (state.layoutMode == .railOnly || state.layoutMode == .expanded) {
            modeBeforeCollapse = state.layoutMode
        } else if mode == .railOnly || mode == .expanded {
            modeBeforeCollapse = mode
        }

        state.layoutMode = mode
        lastNonDisabledMode = mode
        commitState(animated: animated)
        return true
    }

    /// Toggles between `0pt` hidden mode (`.collapsedEdge`) and the previous active mode (`44pt` rail or expanded pane).
    public func toggleCollapsedEdge(animated: Bool = false) {
        guard state.isFeatureEnabled else { return }
        if state.layoutMode == .collapsedEdge {
            let restoreMode = (modeBeforeCollapse == .railOnly || modeBeforeCollapse == .expanded)
                ? modeBeforeCollapse
                : .railOnly
            _ = setLayoutMode(restoreMode, animated: animated)
        } else if state.layoutMode == .railOnly || state.layoutMode == .expanded {
            modeBeforeCollapse = state.layoutMode
            _ = setLayoutMode(.collapsedEdge, animated: animated)
        } else {
            _ = setLayoutMode(.railOnly, animated: animated)
        }
    }

    /// Updates the expanded content pane width, clamped strictly to `280...640pt`.
    public func setContentWidth(_ width: CGFloat, animated: Bool = false) {
        let clamped = SidePanelMetrics.clampedContentWidth(width)
        guard state.contentWidth != clamped else { return }
        state.contentWidth = clamped
        commitState(animated: animated)
    }

    /// Updates horizontal docking side (`.right` default or `.left`) for the 44px rail and content pane.
    public func setPosition(_ position: SidePanelPosition) {
        railView.setPosition(position)
    }

    // MARK: - Navigation & AI Read Authorization

    /// Navigates `@sidepanel` to `rawInput`.
    /// ALWAYS validates through `PrismCoreService.controlSidepanel(command: .navigate, ...)` first;
    /// if Rust rejects the URL (e.g. Zero-AI banking domain or cross-pane Taint), the independent
    /// CEF host is NOT navigated and the previous page remains untouched.
    @discardableResult
    public func navigate(to rawInput: String) throws -> SidePanelResult {
        let resolvedURL = AddressBarInputResolver.resolve(rawInput)

        // Ensure the panel is enabled before navigating; if closed, open directly through Rust guard.
        if !hasLiveWebContents {
            return try open(
                url: resolvedURL,
                layoutMode: state.layoutMode == .disabled ? .expanded : state.layoutMode,
                aiReadEnabled: state.isAiReadEnabled,
                animated: false
            )
        }

        let rustResult: SidePanelResult
        do {
            rustResult = try coreService.controlSidepanel(
                command: .navigate,
                url: resolvedURL,
                aiReadEnabled: nil
            )
        } catch let prismError as PrismError {
            // Security invariant: never load a Zero-AI or taint-rejected URL into CEF.
            recordNavigationError(prismError)
            commitState(animated: false)
            throw prismError
        }

        guard let handle = cefHostHandle, !prism_cef_host_is_torn_down(handle) else {
            return rustResult
        }

        let effectiveURL = rustResult.currentUrl ?? resolvedURL
        state.isLoading = true
        let accepted = effectiveURL.withCString { cUrl in
            prism_cef_host_navigate(handle, cUrl)
        }

        if accepted {
            clearNavigationError()
            state.activeContentKind = .web
            state.shouldResetToGoogleOnNextOpen = false
            state.activePinnedAppID = matchingPinnedAppID(for: effectiveURL)
            syncNavigationMetadataFromHost(fallbackURL: effectiveURL)
        } else {
            state.isLoading = false
            syncBlockedCountFromHost()
            state.lastNavigationErrorMessage = "已封鎖資源：\(effectiveURL)"
        }

        prism_cef_host_refresh_view_display(handle)
        commitState(animated: false)
        return rustResult
    }

    /// Synchronizes the `Allow AI Read` permission with Rust `PrismCoreService.controlSidepanel(.toggleAiRead)`.
    @discardableResult
    public func setAiReadEnabled(_ enabled: Bool) throws -> SidePanelResult {
        let rustResult = try coreService.controlSidepanel(
            command: .toggleAiRead,
            url: nil,
            aiReadEnabled: enabled
        )
        state.isAiReadEnabled = rustResult.aiReadEnabled
        commitState(animated: false)
        return rustResult
    }

    @discardableResult
    public func goBack() -> Bool {
        guard let handle = cefHostHandle else { return false }
        let previousURL = state.currentUrl ?? Self.readHostURL(handle)

        isValidatingHistoryNavigation = true
        defer { isValidatingHistoryNavigation = false }

        guard prism_cef_host_go_back(handle) else { return false }
        let candidateURL = Self.readHostURL(handle)
        if !candidateURL.isEmpty {
            do {
                _ = try coreService.controlSidepanel(command: .navigate, url: candidateURL, aiReadEnabled: nil)
                clearNavigationError()
            } catch let prismError as PrismError {
                _ = prism_cef_host_go_forward(handle)
                recordNavigationError(prismError)
                syncNavigationMetadataFromHost(fallbackURL: previousURL)
                state.activePinnedAppID = state.currentUrl.flatMap(matchingPinnedAppID(for:))
                prism_cef_host_refresh_view_display(handle)
                commitState(animated: false)
                return false
            } catch {
                _ = prism_cef_host_go_forward(handle)
                state.lastNavigationErrorMessage = error.localizedDescription
                syncNavigationMetadataFromHost(fallbackURL: previousURL)
                state.activePinnedAppID = state.currentUrl.flatMap(matchingPinnedAppID(for:))
                prism_cef_host_refresh_view_display(handle)
                commitState(animated: false)
                return false
            }
        }

        syncNavigationMetadataFromHost(fallbackURL: candidateURL)
        state.activePinnedAppID = state.currentUrl.flatMap(matchingPinnedAppID(for:))
        prism_cef_host_refresh_view_display(handle)
        commitState(animated: false)
        return true
    }

    @discardableResult
    public func goForward() -> Bool {
        guard let handle = cefHostHandle else { return false }
        let previousURL = state.currentUrl ?? Self.readHostURL(handle)

        isValidatingHistoryNavigation = true
        defer { isValidatingHistoryNavigation = false }

        guard prism_cef_host_go_forward(handle) else { return false }
        let candidateURL = Self.readHostURL(handle)
        if !candidateURL.isEmpty {
            do {
                _ = try coreService.controlSidepanel(command: .navigate, url: candidateURL, aiReadEnabled: nil)
                clearNavigationError()
            } catch let prismError as PrismError {
                _ = prism_cef_host_go_back(handle)
                recordNavigationError(prismError)
                syncNavigationMetadataFromHost(fallbackURL: previousURL)
                state.activePinnedAppID = state.currentUrl.flatMap(matchingPinnedAppID(for:))
                prism_cef_host_refresh_view_display(handle)
                commitState(animated: false)
                return false
            } catch {
                _ = prism_cef_host_go_back(handle)
                state.lastNavigationErrorMessage = error.localizedDescription
                syncNavigationMetadataFromHost(fallbackURL: previousURL)
                state.activePinnedAppID = state.currentUrl.flatMap(matchingPinnedAppID(for:))
                prism_cef_host_refresh_view_display(handle)
                commitState(animated: false)
                return false
            }
        }

        syncNavigationMetadataFromHost(fallbackURL: candidateURL)
        state.activePinnedAppID = state.currentUrl.flatMap(matchingPinnedAppID(for:))
        prism_cef_host_refresh_view_display(handle)
        commitState(animated: false)
        return true
    }

    @discardableResult
    public func reload() -> Bool {
        guard let handle = cefHostHandle else { return false }
        state.isLoading = true
        let reloaded = prism_cef_host_reload(handle)
        if reloaded {
            syncNavigationMetadataFromHost(fallbackURL: state.currentUrl ?? AddressBarInputResolver.blankURL)
        } else {
            state.isLoading = false
            syncBlockedCountFromHost()
        }
        prism_cef_host_refresh_view_display(handle)
        commitState(animated: false)
        return reloaded
    }

    /// Evaluates a subresource request through `@sidepanel`'s isolated `CefBridge` `OnBeforeResourceLoad`
    /// hook (`CefBridge` -> `PrismCoreService.evaluateNetworkRequest` -> Rust `adblock-rust`).
    @discardableResult
    public func evaluateSubresourceRequest(
        requestURL: String,
        resourceType: String,
        sourceURL: String? = nil
    ) -> PrismNetworkInterceptDecision {
        guard let handle = cefHostHandle else {
            return prism_cef_make_network_decision(false, nil, nil)
        }

        let effectiveSource = sourceURL ?? state.currentUrl ?? AddressBarInputResolver.blankURL
        let decision = requestURL.withCString { reqPtr in
            effectiveSource.withCString { srcPtr in
                resourceType.withCString { typePtr in
                    prism_cef_host_evaluate_resource_request(handle, reqPtr, srcPtr, typePtr)
                }
            }
        }

        syncBlockedCountFromHost()
        prism_cef_host_refresh_view_display(handle)
        commitState(animated: false)
        return decision
    }

    public func dismissNavigationError() {
        guard state.lastNavigationErrorMessage != nil else { return }
        clearNavigationError()
        commitState(animated: false)
    }

    // MARK: - Pinned Apps (Built-in, Custom Shortcuts, and `+` Active Tab Pinning)

    public func addPinnedApp(_ app: SidePanelPinnedApp) {
        guard !state.pinnedApps.contains(where: { $0.id == app.id }) else { return }
        state.pinnedApps.append(app)
        persistPinnedApps()
        commitState(animated: false)
    }

    @discardableResult
    public func addCustomPinnedApp(
        title: String,
        url: String,
        symbolName: String = "globe",
        faviconURL: String? = nil
    ) -> SidePanelPinnedApp {
        let app = SidePanelPinnedApp.custom(
            title: title,
            url: url,
            symbolName: symbolName,
            faviconURL: faviconURL
        )
        addPinnedApp(app)
        return app
    }

    /// Pins the active main browser tab's title, URL, and optional favicon URL into the 44px rail.
    /// Rejects internal pages (`prism://*`) and `about:blank`, deduplicates existing URLs,
    /// and persists changes immediately.
    @discardableResult
    public func addPinnedAppFromMainTab(
        title: String,
        url: String,
        faviconURL: String? = nil,
        symbolName: String = "globe"
    ) -> SidePanelPinnedApp? {
        let trimmedRawURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRawURL.isEmpty else { return nil }

        let resolvedURL = AddressBarInputResolver.resolve(trimmedRawURL)
        guard !AddressBarInputResolver.isInternalPageURL(resolvedURL),
              resolvedURL.caseInsensitiveCompare(AddressBarInputResolver.blankURL) != .orderedSame
        else {
            return nil
        }

        let normalizedKey = Self.canonicalURLComparisonKey(resolvedURL)
        if let existingIndex = state.pinnedApps.firstIndex(where: {
            Self.canonicalURLComparisonKey($0.url) == normalizedKey
        }) {
            var existing = state.pinnedApps[existingIndex]
            if !existing.isBuiltIn {
                let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedTitle.isEmpty {
                    existing.title = trimmedTitle
                }
                let trimmedFavicon = faviconURL?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let trimmedFavicon, !trimmedFavicon.isEmpty {
                    existing.faviconURL = trimmedFavicon
                }
                state.pinnedApps[existingIndex] = existing
                persistPinnedApps()
                commitState(animated: false)
            }
            return existing
        }

        let app = SidePanelPinnedApp.custom(
            title: title,
            url: resolvedURL,
            symbolName: symbolName,
            faviconURL: faviconURL
        )
        state.pinnedApps.append(app)
        persistPinnedApps()
        commitState(animated: false)
        return app
    }

    @discardableResult
    public func addPinnedAppFromMainTab(_ snapshot: SidePanelMainTabSnapshot) -> SidePanelPinnedApp? {
        addPinnedAppFromMainTab(
            title: snapshot.title,
            url: snapshot.url,
            faviconURL: snapshot.faviconURL
        )
    }

    public func removePinnedApp(id: String) {
        let beforeCount = state.pinnedApps.count
        state.pinnedApps.removeAll { $0.id == id }
        guard state.pinnedApps.count != beforeCount else { return }
        if state.activePinnedAppID == id {
            state.activePinnedAppID = nil
        }
        persistPinnedApps()
        commitState(animated: false)
    }

    @discardableResult
    public func selectPinnedApp(id: String, animated: Bool = false) throws -> SidePanelResult {
        guard let app = state.pinnedApps.first(where: { $0.id == id }) else {
            throw PrismError.TargetNotFound(message: "SidePanel pinned app '\(id)' not found")
        }
        let result: SidePanelResult
        if hasLiveWebContents {
            result = try navigate(to: app.url)
            state.activeContentKind = .web
            state.shouldResetToGoogleOnNextOpen = false
            state.layoutMode = .expanded
            lastNonDisabledMode = .expanded
            modeBeforeCollapse = .expanded
        } else {
            result = try open(
                url: app.url,
                layoutMode: .expanded,
                aiReadEnabled: state.isAiReadEnabled,
                animated: animated
            )
        }
        state.activePinnedAppID = app.id
        commitState(animated: animated)
        return result
    }

    // MARK: - Full-Screen Auto-Hide State Machine (macOS NSWindow + YouTube Video)

    /// Called by `BrowserWindowController` on `NSWindowDelegate` full-screen transitions.
    /// Automatically hides the side panel without tearing down live WebContents so exiting
    /// full screen restores the exact prior layout and session instantaneously.
    public func setWindowFullScreen(_ isFullScreen: Bool, animated: Bool = false) {
        guard state.isWindowFullScreen != isFullScreen else { return }
        state.isWindowFullScreen = isFullScreen
        commitState(animated: animated)
    }

    /// Called when an HTML5 video (e.g. YouTube player) enters or exits full-screen playback.
    /// The side panel remains hidden while EITHER window full-screen OR video full-screen is active,
    /// and automatically restores once both have exited.
    public func setVideoFullScreen(_ isFullScreen: Bool, animated: Bool = false) {
        guard state.isVideoFullScreen != isFullScreen else { return }
        state.isVideoFullScreen = isFullScreen
        commitState(animated: animated)
    }

    // MARK: - Citation Reveal Helper (`@agent-ui` `[來源 N]` Click Jump)

    /// Reveals and expands `@sidepanel` when the user clicks a `[來源 N]` citation belonging to `@sidepanel`.
    public func revealForCitation(excerpt: String? = nil, animated: Bool = false) {
        guard state.isFeatureEnabled && hasLiveWebContents else { return }
        state.activeContentKind = .web
        if state.layoutMode != .expanded {
            _ = setLayoutMode(.expanded, animated: animated)
        } else {
            commitState(animated: animated)
        }
        if let excerpt, !excerpt.isEmpty {
            lastHighlightedExcerpt = excerpt
            onHighlightExcerpt?(excerpt)
        }
    }

    // MARK: - SidePanelRailViewDelegate

    public func sidePanelRailViewDidClickCollapsedEdge(_ view: SidePanelRailView) {
        toggleCollapsedEdge(animated: true)
    }

    public func sidePanelRailViewDidToggleCollapse(_ view: SidePanelRailView) {
        toggleCollapsedEdge(animated: true)
    }

    public func sidePanelRailViewDidToggleExpand(_ view: SidePanelRailView) {
        guard state.isFeatureEnabled else { return }
        switch state.layoutMode {
        case .expanded:
            // `>` collapses content pane to 44px rail while preserving live page / Ora AI state.
            _ = setLayoutMode(.railOnly, animated: true)
        case .railOnly, .collapsedEdge, .disabled:
            // `<` expands back to previous page (or Google if closed earlier via bottom `X`).
            _ = setLayoutMode(.expanded, animated: true)
        }
    }

    public func sidePanelRailView(_ view: SidePanelRailView, didSelectPinnedApp app: SidePanelPinnedApp) {
        _ = try? selectPinnedApp(id: app.id, animated: true)
    }

    public func sidePanelRailView(_ view: SidePanelRailView, didSubmitAddressInput input: String) {
        _ = try? navigate(to: input)
    }

    public func sidePanelRailView(_ view: SidePanelRailView, didToggleAiRead enabled: Bool) {
        _ = try? setAiReadEnabled(enabled)
    }

    public func sidePanelRailView(_ view: SidePanelRailView, didResizeContentWidth width: CGFloat) {
        setContentWidth(width, animated: false)
    }

    public func sidePanelRailViewDidRequestBack(_ view: SidePanelRailView) {
        _ = goBack()
    }

    public func sidePanelRailViewDidRequestForward(_ view: SidePanelRailView) {
        _ = goForward()
    }

    public func sidePanelRailViewDidRequestReload(_ view: SidePanelRailView) {
        _ = reload()
    }

    public func sidePanelRailViewDidRequestClose(_ view: SidePanelRailView) {
        // Bottom `X` closes active page, collapses to 44px rail, and marks reset-to-Google on next open.
        closeContentAndReset(animated: true)
    }

    public func sidePanelRailViewDidTriggerEmergencyCancel(_ view: SidePanelRailView) {
        coreService.cancelActiveAgent()
        onEmergencyCancelAgent?()
    }

    public func sidePanelRailViewDidClickOraAI(_ view: SidePanelRailView) {
        toggleOraAIPanel(animated: true)
    }

    public func sidePanelRailViewDidClickMultiAiRelay(_ view: SidePanelRailView) {
        toggleMultiAiRelayPanel(animated: true)
    }

    public func sidePanelRailView(_ view: SidePanelRailView, didClickMcpBridgeButton anchorView: NSView) {
        onClickMcpBridgeButton?(anchorView)
    }

    public func sidePanelRailViewDidClickAddActiveTab(_ view: SidePanelRailView) {
        if let onAddActiveMainTabToPanel {
            onAddActiveMainTabToPanel()
        } else if let snapshot = activeMainTabProvider?() {
            _ = addPinnedAppFromMainTab(snapshot)
        }
    }

    public func sidePanelRailView(_ view: SidePanelRailView, didRequestRemovePinnedApp app: SidePanelPinnedApp) {
        guard !app.isBuiltIn else { return }
        removePinnedApp(id: app.id)
    }

    public func sidePanelRailViewDidDismissErrorBanner(_ view: SidePanelRailView) {
        dismissNavigationError()
    }

    // MARK: - Internal Callback & Physical Teardown Mechanics

    fileprivate func recordBlockedHitFromHost() {
        if syncBlockedCountFromHost() {
            if let handle = cefHostHandle {
                prism_cef_host_refresh_view_display(handle)
            }
            commitState(animated: false)
        }
    }

    fileprivate func handleLoadEndFromHost(pageUrl: String, statusCode: Int32) {
        if isValidatingHistoryNavigation {
            return
        }
        state.isLoading = false
        if !pageUrl.isEmpty {
            state.currentUrl = pageUrl
        }
        let hostTitle = Self.readHostTitle(cefHostHandle)
        if !hostTitle.isEmpty {
            state.currentTitle = hostTitle
        } else if let url = state.currentUrl {
            state.currentTitle = AddressBarInputResolver.displayTitle(for: url)
        }
        _ = syncBlockedCountFromHost()
        commitState(animated: false)
    }

    private func createIsolatedCefHost(initialURL: String) -> SidePanelCefHostBox? {
        let initialWidth = Double(state.contentWidth)
        let initialHeight = 760.0

        let createdHandle: OpaquePointer? = SidePanelMetrics.targetID.withCString { tid in
            initialURL.withCString { urlCStr in
                let config = PrismCefHostConfig(
                    target_kind: .sidePanel,
                    target_id: tid,
                    initial_url: urlCStr,
                    width: initialWidth,
                    height: initialHeight
                )
                return prism_cef_host_create(config)
            }
        }

        guard let handle = createdHandle else {
            return nil
        }

        let relay = SidePanelCallbackRelay()

        let interceptorContext = SidePanelInterceptorContext(
            coreService: coreService,
            onBlockedHit: { [relay] sourceUrl in
                relay.notifyBlockedHit(sourceUrl: sourceUrl)
            }
        )
        let interceptorPtr = Unmanaged.passRetained(interceptorContext).toOpaque()
        prism_cef_host_register_request_interceptor(handle, sidePanelCefRequestInterceptor, interceptorPtr)

        let loadEndContext = SidePanelLoadEndContext { [relay] pageUrl, statusCode in
            relay.notifyLoadEnd(pageUrl: pageUrl, statusCode: statusCode)
        }
        let loadEndPtr = Unmanaged.passRetained(loadEndContext).toOpaque()
        prism_cef_host_register_load_end_callback(handle, sidePanelCefLoadEndCallback, loadEndPtr)

        relay.attach(self)
        return SidePanelCefHostBox(
            handle: handle,
            interceptorCtx: interceptorPtr,
            loadEndCtx: loadEndPtr
        )
    }

    private func teardownLiveWebContentsOnly() {
        railView.mountWebContentView(nil)

        if let box = cefHostBox {
            cefHostBox = nil
            box.physicalTeardownAndDestroy()
        }

        _ = try? coreService.controlSidepanel(command: .close, url: nil, aiReadEnabled: nil)
    }

    private func performPhysicalTeardown(animated: Bool, preserveResetFlag: Bool) {
        teardownLiveWebContentsOnly()

        state.layoutMode = .disabled
        state.currentUrl = nil
        state.currentTitle = "Side Panel"
        state.hasLiveWebContents = false
        state.activePinnedAppID = nil
        state.activeContentKind = .web
        state.blockedRequestCount = 0
        state.canGoBack = false
        state.canGoForward = false
        state.isLoading = false
        if !preserveResetFlag {
            state.shouldResetToGoogleOnNextOpen = false
        }
        clearNavigationError()
        commitState(animated: animated)
    }

    private func persistPinnedApps() {
        SidePanelPinnedAppsPersistence.save(
            state.pinnedApps,
            to: pinnedAppsStore,
            key: pinnedAppsStorageKey
        )
    }

    private func subscribeToPreferenceBroadcasts() {
        let featureToken = notificationCenter.addObserver(
            forName: SidePanelPreferencesBroadcast.didChangeFeatureEnabledNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let enabled = notification.userInfo?[SidePanelPreferencesBroadcast.isEnabledUserInfoKey] as? Bool else {
                return
            }
            MainActor.assumeIsolated {
                _ = self?.setFeatureEnabled(enabled, openLayoutMode: .railOnly, animated: true)
            }
        }
        observerBox.store(featureToken)

        let aiReadToken = notificationCenter.addObserver(
            forName: SidePanelPreferencesBroadcast.didChangeDefaultAiReadNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let enabled = notification.userInfo?[SidePanelPreferencesBroadcast.isEnabledUserInfoKey] as? Bool else {
                return
            }
            MainActor.assumeIsolated {
                _ = try? self?.setAiReadEnabled(enabled)
            }
        }
        observerBox.store(aiReadToken)
    }

    private func syncNavigationMetadataFromHost(fallbackURL: String) {
        guard let handle = cefHostHandle else {
            state.currentUrl = fallbackURL
            state.currentTitle = AddressBarInputResolver.displayTitle(for: fallbackURL)
            state.canGoBack = false
            state.canGoForward = false
            return
        }

        let hostURL = Self.readHostURL(handle)
        let effectiveURL = hostURL.isEmpty ? fallbackURL : hostURL
        state.currentUrl = effectiveURL

        let hostTitle = Self.readHostTitle(handle)
        state.currentTitle = hostTitle.isEmpty
            ? AddressBarInputResolver.displayTitle(for: effectiveURL)
            : hostTitle
        state.canGoBack = prism_cef_host_can_go_back(handle)
        state.canGoForward = prism_cef_host_can_go_forward(handle)
        state.hasLiveWebContents = hasLiveWebContents
        _ = syncBlockedCountFromHost()
    }

    @discardableResult
    private func syncBlockedCountFromHost() -> Bool {
        guard let handle = cefHostHandle else { return false }
        let hostBlocked = Int(prism_cef_host_get_blocked_request_count(handle))
        guard hostBlocked != state.blockedRequestCount else { return false }
        state.blockedRequestCount = hostBlocked
        return true
    }

    private func recordNavigationError(_ error: PrismError) {
        lastNavigationError = error
        switch error {
        case .ZeroAiDomain(let message):
            state.lastNavigationErrorMessage = message.isEmpty
                ? "受保護網域無法在側邊欄開啟。"
                : "受保護網域：\(message)"
        case .TaintCrossOrigin(let message):
            state.lastNavigationErrorMessage = message.isEmpty
                ? "跨來源保護已攔截此導航。"
                : "跨來源保護：\(message)"
        case .UserRejectedRedAction(let message):
            state.lastNavigationErrorMessage = message.isEmpty
                ? "已取消此導航。"
                : "已取消：\(message)"
        default:
            state.lastNavigationErrorMessage = String(describing: error)
        }
    }

    private func clearNavigationError() {
        lastNavigationError = nil
        state.lastNavigationErrorMessage = nil
    }

    private func defaultOpenURL() -> String {
        state.pinnedApps.first?.url ?? SidePanelMetrics.defaultInitialURL
    }

    private func matchingPinnedAppID(for url: String) -> String? {
        let targetKey = Self.canonicalURLComparisonKey(url)
        if let exact = state.pinnedApps.first(where: { Self.canonicalURLComparisonKey($0.url) == targetKey }) {
            return exact.id
        }
        let targetOrigin = AddressBarInputResolver.origin(for: url)
        return state.pinnedApps.first {
            AddressBarInputResolver.origin(for: $0.url) == targetOrigin
        }?.id
    }

    private static func canonicalURLComparisonKey(_ rawURL: String) -> String {
        var normalized = AddressBarInputResolver.resolve(rawURL).lowercased()
        while normalized.hasSuffix("/") && normalized.count > 1 {
            normalized.removeLast()
        }
        return normalized
    }

    private func commitState(animated: Bool) {
        state.hasLiveWebContents = hasLiveWebContents
        railView.apply(state, animated: animated)
        onStateChanged?(state)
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
