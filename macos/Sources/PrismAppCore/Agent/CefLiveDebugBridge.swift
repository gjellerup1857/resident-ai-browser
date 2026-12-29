import AppKit
import CefBridge
import Foundation
import PrismCoreService

// MARK: - Public Live Debug & Native Page Event Models (Swift 6 Sendable)

/// Severity levels for browser console messages captured via `CefDisplayHandler::OnConsoleMessage`.
public enum CefConsoleSeverity: Int32, Sendable, Codable, Comparable, CaseIterable {
    case verbose = 0
    case info = 1
    case warning = 2
    case error = 3

    public static func < (lhs: CefConsoleSeverity, rhs: CefConsoleSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var cefLevel: PrismCefConsoleLogLevel {
        switch self {
        case .verbose: return .verbose
        case .info: return .info
        case .warning: return .warning
        case .error: return .error
        }
    }

    public init(levelName: String) {
        switch levelName.lowercased() {
        case "verbose", "debug": self = .verbose
        case "warning", "warn": self = .warning
        case "error", "fatal": self = .error
        default: self = .info
        }
    }
}

/// Single captured browser console entry from the per-host bounded 200-entry ring buffer.
public struct CefConsoleLogEntry: Sendable, Codable, Equatable {
    public let level: String
    public let message: String
    public let source: String
    public let line: Int32
    public let timestamp: Int64

    public var severity: CefConsoleSeverity {
        CefConsoleSeverity(levelName: level)
    }

    public init(
        level: String,
        message: String,
        source: String,
        line: Int32,
        timestamp: Int64
    ) {
        self.level = level
        self.message = message
        self.source = source
        self.line = line
        self.timestamp = timestamp
    }
}

/// Single failed (`status >= 400` or transport failure) network request captured via
/// `OnResourceLoadComplete` / `OnLoadError`. All URLs have userinfo, fragments, and sensitive
/// query parameters stripped; Cookie and Authorization headers are never recorded.
public struct CefFailedNetworkRequest: Sendable, Codable, Equatable {
    public let method: String
    public let url: String
    public let resourceType: String
    public let statusCode: Int32
    public let errorText: String
    public let timestamp: Int64

    enum CodingKeys: String, CodingKey {
        case method
        case url
        case resourceType = "resource_type"
        case statusCode = "status_code"
        case errorText = "error_text"
        case timestamp
    }

    public init(
        method: String,
        url: String,
        resourceType: String,
        statusCode: Int32,
        errorText: String,
        timestamp: Int64
    ) {
        self.method = method
        self.url = url
        self.resourceType = resourceType
        self.statusCode = statusCode
        self.errorText = errorText
        self.timestamp = timestamp
    }
}

/// Viewport capture rectangle in top-left CSS viewport coordinates (points).
public struct CefCaptureRect: Sendable, Equatable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// Native page text-selection event emitted over `__PRISM_BRIDGE_EVENT__:`.
public struct CefSelectionEventPayload: Sendable, Codable, Equatable {
    public let text: String
    public let rectX: Double
    public let rectY: Double
    public let rectWidth: Double
    public let rectHeight: Double
    public let pageURL: String
    public let timestampMs: Int64

    enum CodingKeys: String, CodingKey {
        case text
        case rectX = "rect_x"
        case rectY = "rect_y"
        case rectWidth = "rect_width"
        case rectHeight = "rect_height"
        case pageURL = "page_url"
        case timestampMs = "timestamp_ms"
    }

    public init(
        text: String,
        rectX: Double,
        rectY: Double,
        rectWidth: Double,
        rectHeight: Double,
        pageURL: String,
        timestampMs: Int64
    ) {
        self.text = text
        self.rectX = rectX
        self.rectY = rectY
        self.rectWidth = rectWidth
        self.rectHeight = rectHeight
        self.pageURL = pageURL
        self.timestampMs = timestampMs
    }
}

/// Recorded user DOM interaction event emitted over `__PRISM_BRIDGE_EVENT__:`.
/// Password and payment fields always emit `value == ""` and `valueRedacted == true`.
public struct CefRecorderActionPayload: Sendable, Codable, Equatable {
    public let actionType: String
    public let selector: String
    public let tagName: String
    public let inputType: String
    public let value: String
    public let valueRedacted: Bool
    public let key: String
    public let scrollX: Double
    public let scrollY: Double
    public let pageURL: String
    public let timestampMs: Int64

    enum CodingKeys: String, CodingKey {
        case actionType = "action_type"
        case selector
        case tagName = "tag_name"
        case inputType = "input_type"
        case value
        case valueRedacted = "value_redacted"
        case key
        case scrollX = "scroll_x"
        case scrollY = "scroll_y"
        case pageURL = "page_url"
        case timestampMs = "timestamp_ms"
    }

    public init(
        actionType: String,
        selector: String,
        tagName: String = "",
        inputType: String = "",
        value: String = "",
        valueRedacted: Bool = false,
        key: String = "",
        scrollX: Double = 0,
        scrollY: Double = 0,
        pageURL: String = "",
        timestampMs: Int64 = 0
    ) {
        self.actionType = actionType
        self.selector = selector
        self.tagName = tagName
        self.inputType = inputType
        self.value = value
        self.valueRedacted = valueRedacted
        self.key = key
        self.scrollX = scrollX
        self.scrollY = scrollY
        self.pageURL = pageURL
        self.timestampMs = timestampMs
    }
}

/// DOM `MutationObserver` notification payload emitted over `__PRISM_BRIDGE_EVENT__:`.
public struct CefDomMutationPayload: Sendable, Codable, Equatable {
    public let subscriptionID: String
    public let selector: String
    public let summary: String
    public let addedCount: Int
    public let removedCount: Int
    public let attributeName: String
    public let pageURL: String
    public let timestampMs: Int64

    enum CodingKeys: String, CodingKey {
        case subscriptionID = "subscription_id"
        case selector
        case summary
        case addedCount = "added_count"
        case removedCount = "removed_count"
        case attributeName = "attribute_name"
        case pageURL = "page_url"
        case timestampMs = "timestamp_ms"
    }

    public init(
        subscriptionID: String,
        selector: String,
        summary: String,
        addedCount: Int,
        removedCount: Int,
        attributeName: String = "",
        pageURL: String = "",
        timestampMs: Int64 = 0
    ) {
        self.subscriptionID = subscriptionID
        self.selector = selector
        self.summary = summary
        self.addedCount = addedCount
        self.removedCount = removedCount
        self.attributeName = attributeName
        self.pageURL = pageURL
        self.timestampMs = timestampMs
    }
}

/// Video chapter entry extracted from HTML5 `<track kind="chapters">` or page timeline markers.
public struct CefVideoChapter: Sendable, Codable, Equatable {
    public let title: String
    public let startSeconds: Double
    public let endSeconds: Double?

    enum CodingKeys: String, CodingKey {
        case title
        case startSeconds = "start_seconds"
        case endSeconds = "end_seconds"
    }

    public init(title: String, startSeconds: Double, endSeconds: Double? = nil) {
        self.title = title
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }
}

/// Video subtitle cue entry extracted from HTML5 `<video>.textTracks`.
public struct CefVideoSubtitleCue: Sendable, Codable, Equatable {
    public let startSeconds: Double
    public let endSeconds: Double
    public let text: String

    enum CodingKeys: String, CodingKey {
        case startSeconds = "start_seconds"
        case endSeconds = "end_seconds"
        case text
    }

    public init(startSeconds: Double, endSeconds: Double, text: String) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.text = text
    }
}

/// Extracted `<video>` playback state, subtitles, and chapters from a live page.
public struct CefVideoStatePayload: Sendable, Codable, Equatable {
    public let hasVideo: Bool
    public let title: String
    public let pageURL: String
    public let currentTimeSeconds: Double
    public let durationSeconds: Double
    public let paused: Bool
    public let playbackRate: Double
    public let subtitles: [CefVideoSubtitleCue]
    public let chapters: [CefVideoChapter]
    public let timestampMs: Int64

    enum CodingKeys: String, CodingKey {
        case hasVideo = "has_video"
        case title
        case pageURL = "page_url"
        case currentTimeSeconds = "current_time_seconds"
        case durationSeconds = "duration_seconds"
        case paused
        case playbackRate = "playback_rate"
        case subtitles
        case chapters
        case timestampMs = "timestamp_ms"
    }

    public init(
        hasVideo: Bool,
        title: String,
        pageURL: String,
        currentTimeSeconds: Double,
        durationSeconds: Double,
        paused: Bool,
        playbackRate: Double,
        subtitles: [CefVideoSubtitleCue] = [],
        chapters: [CefVideoChapter] = [],
        timestampMs: Int64 = 0
    ) {
        self.hasVideo = hasVideo
        self.title = title
        self.pageURL = pageURL
        self.currentTimeSeconds = currentTimeSeconds
        self.durationSeconds = durationSeconds
        self.paused = paused
        self.playbackRate = playbackRate
        self.subtitles = subtitles
        self.chapters = chapters
        self.timestampMs = timestampMs
    }
}

/// Structured native event received via the isolated `__PRISM_BRIDGE_EVENT__:` channel.
public enum CefPageEvent: Sendable, Equatable {
    case selection(CefSelectionEventPayload)
    case recorderAction(CefRecorderActionPayload)
    case domMutation(CefDomMutationPayload)
    case videoState(CefVideoStatePayload)
    case custom(rawJSON: String)
}

/// Errors produced by `CefLiveDebugBridge` when host operations cannot complete safely.
/// Zero-AI policy violations always throw `PrismError.ZeroAiDomain` directly.
public enum CefLiveDebugError: Error, LocalizedError, Sendable, Equatable {
    case hostTornDown
    case screenshotUnavailable
    case invalidArgument(String)
    case injectionFailed(String)
    case decodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .hostTornDown:
            return "CEF host has already been torn down."
        case .screenshotUnavailable:
            return "Unable to capture PNG screenshot: host view is unavailable or has empty bounds."
        case let .invalidArgument(reason):
            return "Invalid live debug bridge argument: \(reason)"
        case let .injectionFailed(reason):
            return "Failed to inject live debug bridge payload: \(reason)"
        case let .decodingFailed(reason):
            return "Failed to decode live debug bridge JSON payload: \(reason)"
        }
    }
}

// MARK: - Nonisolated Callback Context Box (Swift 6 Safe Registration)

private final class PageEventCallbackBox: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    let dispatchHandler: @Sendable (PrismCefPageEventKind, String, String) -> Void

    init(
        dispatchHandler: @escaping @Sendable (PrismCefPageEventKind, String, String) -> Void
    ) {
        self.dispatchHandler = dispatchHandler
    }

    var isActive: Bool {
        lock.lock()
        let current = active
        lock.unlock()
        return current
    }

    func deactivate() {
        lock.lock()
        active = false
        lock.unlock()
    }

    func invokeIfActive(kind: PrismCefPageEventKind, payloadJSON: String, hostURL: String) {
        guard isActive else { return }
        dispatchHandler(kind, payloadJSON, hostURL)
    }
}

private final class PageEventRegistrationStore: @unchecked Sendable {
    private let lock = NSLock()
    private var registrations: [UInt: Unmanaged<PageEventCallbackBox>] = [:]

    func store(_ unmanaged: Unmanaged<PageEventCallbackBox>, for key: UInt) -> Unmanaged<PageEventCallbackBox>? {
        lock.lock()
        let previous = registrations.updateValue(unmanaged, forKey: key)
        lock.unlock()
        return previous
    }

    func remove(for key: UInt) -> Unmanaged<PageEventCallbackBox>? {
        lock.lock()
        let existing = registrations.removeValue(forKey: key)
        lock.unlock()
        return existing
    }

    func isRegistered(for key: UInt) -> Bool {
        lock.lock()
        let present = (registrations[key] != nil)
        lock.unlock()
        return present
    }

    func removeAll() -> [Unmanaged<PageEventCallbackBox>] {
        lock.lock()
        let values = Array(registrations.values)
        registrations.removeAll()
        lock.unlock()
        return values
    }

    deinit {
        // Release Swift-owned boxes without touching potentially destroyed C host handles.
        // Callers must invoke `stopObservingPageEvents(on:)` before `prism_cef_host_destroy`.
        for unmanaged in removeAll() {
            unmanaged.takeUnretainedValue().deactivate()
            unmanaged.release()
        }
    }
}

private func prismCefLiveDebugPageEventTrampoline(
    _ handle: OpaquePointer,
    _ kind: PrismCefPageEventKind,
    _ payloadPtr: UnsafePointer<CChar>,
    _ rawContext: UnsafeMutableRawPointer?
) {
    guard let rawContext else { return }
    let box = Unmanaged<PageEventCallbackBox>.fromOpaque(rawContext).takeUnretainedValue()
    let payloadJSON = String(cString: payloadPtr)
    // Safely snapshot the live host URL while C's `page_event_dispatch_mutex` guarantees handle liveness.
    var urlBuf = [CChar](repeating: 0, count: Int(PRISM_CEF_MAX_URL_LEN))
    _ = prism_cef_host_copy_current_url(handle, &urlBuf, urlBuf.count)
    let hostURL = urlBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    box.invokeIfActive(kind: kind, payloadJSON: payloadJSON, hostURL: hostURL)
}

// MARK: - CefLiveDebugBridge (@MainActor Privileged Bridge Facade)

/// Swift 6 `@MainActor` facade over CefBridge's privileged live-rendering hooks (BP-04):
/// - Bounded Console log ring buffer & isolated `__PRISM_BRIDGE_EVENT__:` channel
/// - Bounded Failed Network request ring buffer (sanitized URLs, zero Cookie/Auth headers)
/// - Native viewport & element-rect PNG screenshot capture
/// - Isolated Page Remodeling CSS/JS injection & one-click restore
/// - Native DOM observers for Selection Action Bar, Action Recorder, DOM Mutation Subscriptions,
///   and `<video>` Timeline / Seek control
///
/// **Security Invariant**: Every data read and script injection entry point performs a mandatory
/// double-check against `ZeroAiPolicyEvaluator` (both the explicit URL and the live host URL).
/// Any Zero-AI hit immediately aborts with `PrismError.ZeroAiDomain` and reads 0 bytes.
@MainActor
public final class CefLiveDebugBridge {
    private let coreService: PrismCoreService
    private let zeroAiEvaluator: ZeroAiPolicyEvaluator
    private let registrationStore = PageEventRegistrationStore()

    public init(coreService: PrismCoreService) {
        self.coreService = coreService
        self.zeroAiEvaluator = ZeroAiPolicyEvaluator(zeroAiConfigPath: coreService.zeroAiConfigPath)
    }

    // MARK: - Mandatory Zero-AI Policy Gate

    /// Evaluates whether `url` is blocked under the active `SecurityPolicyConfig` + `zero_ai_domains.toml`.
    public func isZeroAiBlocked(url: String) -> Bool {
        let policy = coreService.getSecurityPolicy()
        return zeroAiEvaluator.isBlocked(url: url, policy: policy)
    }

    /// Reads the host's live URL from CefBridge.
    public func currentURL(of handle: OpaquePointer) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PRISM_CEF_MAX_URL_LEN))
        _ = prism_cef_host_copy_current_url(handle, &buffer, buffer.count)
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    /// Enforces host liveness and double-checks Zero-AI domain protection against both
    /// `explicitURL` (if provided) and the host's actual current URL.
    ///
    /// - Throws: `CefLiveDebugError.hostTornDown` or `PrismError.ZeroAiDomain`.
    public func assertAllowedForLiveDebug(
        handle: OpaquePointer,
        explicitURL: String? = nil
    ) throws {
        guard !prism_cef_host_is_torn_down(handle) else {
            throw CefLiveDebugError.hostTornDown
        }
        let policy = coreService.getSecurityPolicy()
        if let explicitURL, !explicitURL.isEmpty,
           zeroAiEvaluator.isBlocked(url: explicitURL, policy: policy)
        {
            throw PrismError.ZeroAiDomain(
                message: "Zero-AI domain protection blocked live debug access for \(explicitURL)."
            )
        }
        let liveURL = currentURL(of: handle)
        if !liveURL.isEmpty, zeroAiEvaluator.isBlocked(url: liveURL, policy: policy) {
            throw PrismError.ZeroAiDomain(
                message: "Zero-AI domain protection blocked live debug access for \(liveURL)."
            )
        }
    }

    // MARK: - 1. Console Log Capture

    /// Fetches up to `limit` captured console logs with severity `>= minLevel` from `handle`.
    public func fetchConsoleLogs(
        from handle: OpaquePointer,
        url: String? = nil,
        minLevel: CefConsoleSeverity = .verbose,
        limit: Int = 100
    ) throws -> [CefConsoleLogEntry] {
        try assertAllowedForLiveDebug(handle: handle, explicitURL: url)
        let boundedLimit = max(0, min(limit, Int(PRISM_CEF_DEBUG_RING_BUFFER_CAPACITY)))
        let jsonString = copySizedUTF8String { buf, cap in
            prism_cef_host_copy_console_logs_json(handle, minLevel.cefLevel, boundedLimit, buf, cap)
        }
        return try decodeJSONArray(jsonString, as: CefConsoleLogEntry.self)
    }

    /// Clears the host's console log ring buffer.
    public func clearConsoleLogs(on handle: OpaquePointer) {
        prism_cef_host_clear_console_logs(handle)
    }

    // MARK: - 2. Failed Network Request Capture (Sanitized, Zero Cookie/Auth)

    /// Fetches up to `limit` failed or HTTP `>= 400` network requests from `handle`.
    public func fetchFailedNetworkRequests(
        from handle: OpaquePointer,
        url: String? = nil,
        limit: Int = 100
    ) throws -> [CefFailedNetworkRequest] {
        try assertAllowedForLiveDebug(handle: handle, explicitURL: url)
        let boundedLimit = max(0, min(limit, Int(PRISM_CEF_DEBUG_RING_BUFFER_CAPACITY)))
        let jsonString = copySizedUTF8String { buf, cap in
            prism_cef_host_copy_failed_network_requests_json(handle, boundedLimit, buf, cap)
        }
        return try decodeJSONArray(jsonString, as: CefFailedNetworkRequest.self)
    }

    /// Clears the host's failed network request ring buffer.
    public func clearFailedNetworkRequests(on handle: OpaquePointer) {
        prism_cef_host_clear_failed_network_requests(handle)
    }

    // MARK: - 3. Real Viewport / Sub-Rect PNG Screenshot

    /// Captures a real PNG screenshot of the host's viewport (or `rect` in top-left CSS viewport
    /// coordinates) and returns a standard Base64 string.
    public func captureScreenshotPNGBase64(
        from handle: OpaquePointer,
        url: String? = nil,
        rect: CefCaptureRect? = nil
    ) throws -> String {
        try assertAllowedForLiveDebug(handle: handle, explicitURL: url)

        let rx = rect?.x ?? 0.0
        let ry = rect?.y ?? 0.0
        let rw = rect?.width ?? 0.0
        let rh = rect?.height ?? 0.0

        // Probe exact Base64 length first so large Retina screenshots never fail on buffer sizing.
        let requiredBytes = prism_cef_host_capture_png_base64(handle, rx, ry, rw, rh, nil, 0)
        guard requiredBytes > 0 else {
            throw CefLiveDebugError.screenshotUnavailable
        }

        // Allocate with modest headroom in case viewport content changes slightly between probe & capture.
        let capacity = requiredBytes + max(65_536, requiredBytes / 4) + 1
        var buffer = [CChar](repeating: 0, count: capacity)
        let written = prism_cef_host_capture_png_base64(handle, rx, ry, rw, rh, &buffer, buffer.count)
        guard written > 0 else {
            throw CefLiveDebugError.screenshotUnavailable
        }
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    // MARK: - 4. Isolated Page Remodeling CSS / JS & One-Click Restore

    /// Applies isolated page-remodeling CSS (`style[data-prism-remodel="1"]`) and/or cleanup-aware
    /// script without touching Prism Shields or Chrome Extension styles.
    public func applyPageRemodel(
        to handle: OpaquePointer,
        url: String? = nil,
        css: String?,
        script: String? = nil
    ) throws {
        try assertAllowedForLiveDebug(handle: handle, explicitURL: url)
        let trimmedCSS = css?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedScript = script?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCSS = (trimmedCSS?.isEmpty == false)
        let hasScript = (trimmedScript?.isEmpty == false)
        guard hasCSS || hasScript else {
            throw CefLiveDebugError.invalidArgument("At least one of `css` or `script` must be non-empty.")
        }

        let applied: Bool = withOptionalCString(hasCSS ? css : nil) { cssPtr in
            withOptionalCString(hasScript ? script : nil) { scriptPtr in
                prism_cef_host_apply_remodel_css_and_script(handle, cssPtr, scriptPtr)
            }
        }
        guard applied else {
            throw CefLiveDebugError.injectionFailed("CefBridge rejected page remodel injection.")
        }
    }

    /// Restores the page by executing `window.__prismRemodelCleanup?.()` and removing all
    /// remodel-owned nodes without affecting Prism Shields or Chrome Extensions.
    @discardableResult
    public func clearPageRemodel(on handle: OpaquePointer) -> Bool {
        prism_cef_host_clear_remodel(handle)
    }

    /// Returns whether an active remodel stylesheet/script is currently applied on `handle`.
    public func isPageRemodelActive(on handle: OpaquePointer) -> Bool {
        prism_cef_host_is_remodel_active(handle)
    }

    // MARK: - 5. Privileged Native Page Event Observation (`__PRISM_BRIDGE_EVENT__:`)

    /// Registers a per-host observer for structured page events (`selection`, `recorder_action`,
    /// `dom_mutation`, `video_state`). Incoming events are re-checked against Zero-AI protection
    /// on the MainActor before being delivered to `onEvent`.
    ///
    /// Call `stopObservingPageEvents(on:)` before calling `prism_cef_host_destroy(handle)`.
    public func observePageEvents(
        on handle: OpaquePointer,
        onEvent: @escaping @MainActor @Sendable (CefPageEvent) -> Void
    ) {
        let key = UInt(bitPattern: handle)
        let box = PageEventCallbackBox { [weak self] kind, payloadJSON, hostURL in
            let parsedEvent = Self.decodePageEvent(kind: kind, payloadJSON: payloadJSON)
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.registrationStore.isRegistered(for: key) else { return }
                let policy = self.coreService.getSecurityPolicy()
                if !hostURL.isEmpty, self.zeroAiEvaluator.isBlocked(url: hostURL, policy: policy) {
                    return
                }
                if let eventURL = Self.extractEventURL(from: parsedEvent),
                   !eventURL.isEmpty,
                   self.zeroAiEvaluator.isBlocked(url: eventURL, policy: policy)
                {
                    return
                }
                onEvent(parsedEvent)
            }
        }

        let retained = Unmanaged.passRetained(box)
        let previous = registrationStore.store(retained, for: key)

        prism_cef_host_register_page_event_callback(
            handle,
            prismCefLiveDebugPageEventTrampoline,
            retained.toOpaque()
        )

        if let previous {
            previous.takeUnretainedValue().deactivate()
            previous.release()
        }
    }

    /// Unregisters the page event observer for `handle` and drains any in-flight native dispatches.
    public func stopObservingPageEvents(on handle: OpaquePointer) {
        let key = UInt(bitPattern: handle)
        prism_cef_host_register_page_event_callback(handle, nil, nil)
        if let existing = registrationStore.remove(for: key) {
            existing.takeUnretainedValue().deactivate()
            existing.release()
        }
    }

    // MARK: - 6. Selection Action Bar Observer Script

    /// Installs or removes the native text-selection observer that emits `selection` events
    /// (selected text + viewport bounding rect) via `__PRISM_BRIDGE_EVENT__:`.
    /// Automatically excludes password and sensitive input fields.
    public func installSelectionObserver(
        on handle: OpaquePointer,
        url: String? = nil,
        enabled: Bool = true
    ) throws {
        if enabled {
            try assertAllowedForLiveDebug(handle: handle, explicitURL: url)
        } else if prism_cef_host_is_torn_down(handle) {
            throw CefLiveDebugError.hostTornDown
        }

        let script: String
        if enabled {
            script = Self.selectionObserverInstallScript
        } else {
            script = """
            (function(){
              if(window.__prismSelectionObserver && typeof window.__prismSelectionObserver.dispose==='function'){
                window.__prismSelectionObserver.dispose();
              }
              delete window.__prismSelectionObserver;
            })();
            """
        }
        try injectPrivilegedScript(handle: handle, script: script, origin: "prism://selection-observer.js")
    }

    // MARK: - 7. Action Recorder Observer Script

    /// Installs or stops the user interaction recorder (`click`, `input`, `change`, `keydown`, `scroll`).
    /// Sensitive fields (`password`, `credit-card`, `cvv`, `token`, `otp`, etc.) are automatically
    /// redacted inside the page before emission (`value: ""`, `value_redacted: true`).
    public func installActionRecorder(
        on handle: OpaquePointer,
        url: String? = nil,
        enabled: Bool
    ) throws {
        if enabled {
            try assertAllowedForLiveDebug(handle: handle, explicitURL: url)
        } else if prism_cef_host_is_torn_down(handle) {
            throw CefLiveDebugError.hostTornDown
        }

        let script: String
        if enabled {
            script = Self.actionRecorderInstallScript
        } else {
            script = """
            (function(){
              if(window.__prismActionRecorder && typeof window.__prismActionRecorder.dispose==='function'){
                window.__prismActionRecorder.dispose();
              }
              delete window.__prismActionRecorder;
            })();
            """
        }
        try injectPrivilegedScript(handle: handle, script: script, origin: "prism://action-recorder.js")
    }

    // MARK: - 8. DOM MutationObserver Subscriptions

    /// Subscribes to throttled `MutationObserver` notifications for elements matching `selector`.
    public func subscribeDomMutations(
        on handle: OpaquePointer,
        url: String? = nil,
        subscriptionID: String,
        selector: String,
        throttleMs: Int = 250
    ) throws {
        try assertAllowedForLiveDebug(handle: handle, explicitURL: url)
        let cleanID = subscriptionID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSelector = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty else {
            throw CefLiveDebugError.invalidArgument("subscriptionID must not be empty.")
        }
        guard !cleanSelector.isEmpty else {
            throw CefLiveDebugError.invalidArgument("selector must not be empty.")
        }
        let safeThrottle = max(50, min(throttleMs, 10_000))
        let idJSON = Self.encodeJSStringLiteral(cleanID)
        let selJSON = Self.encodeJSStringLiteral(cleanSelector)

        let script = """
        (function(){
          var id=\(idJSON);
          var sel=\(selJSON);
          var throttle=\(safeThrottle);
          window.__prismDomSubscriptions=window.__prismDomSubscriptions||{};
          if(window.__prismDomSubscriptions[id]){
            try{window.__prismDomSubscriptions[id].disconnect();}catch(_e){}
            delete window.__prismDomSubscriptions[id];
          }
          var target=null;
          try{target=document.querySelector(sel);}catch(_e){}
          if(!target){target=document.body||document.documentElement;}
          if(!target){return;}
          var pending={added:0,removed:0,attr:'',timer:null};
          var flush=function(){
            pending.timer=null;
            var payload={
              kind:'dom_mutation',
              subscription_id:id,
              selector:sel,
              summary:'+'+pending.added+'/-'+pending.removed+(pending.attr?(' attr:'+pending.attr):''),
              added_count:pending.added,
              removed_count:pending.removed,
              attribute_name:pending.attr,
              page_url:String(window.location.href||''),
              timestamp_ms:Date.now()
            };
            pending.added=0;pending.removed=0;pending.attr='';
            console.debug('__PRISM_BRIDGE_EVENT__:'+JSON.stringify(payload));
          };
          var obs=new MutationObserver(function(mutations){
            for(var i=0;i<mutations.length;i++){
              var m=mutations[i];
              if(m.addedNodes){pending.added+=m.addedNodes.length;}
              if(m.removedNodes){pending.removed+=m.removedNodes.length;}
              if(m.type==='attributes'&&m.attributeName&&!pending.attr){pending.attr=String(m.attributeName);}
            }
            if(!pending.timer){pending.timer=setTimeout(flush,throttle);}
          });
          obs.observe(target,{childList:true,subtree:true,attributes:true,characterData:true});
          window.__prismDomSubscriptions[id]={
            disconnect:function(){
              if(pending.timer){clearTimeout(pending.timer);pending.timer=null;}
              obs.disconnect();
            }
          };
        })();
        """
        try injectPrivilegedScript(handle: handle, script: script, origin: "prism://dom-mutation-sub.js")
    }

    /// Disconnects and removes a DOM `MutationObserver` subscription by ID.
    public func unsubscribeDomMutations(
        on handle: OpaquePointer,
        subscriptionID: String
    ) {
        guard !prism_cef_host_is_torn_down(handle) else { return }
        let cleanID = subscriptionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty else { return }
        let idJSON = Self.encodeJSStringLiteral(cleanID)
        let script = """
        (function(){
          var id=\(idJSON);
          if(window.__prismDomSubscriptions && window.__prismDomSubscriptions[id]){
            try{window.__prismDomSubscriptions[id].disconnect();}catch(_e){}
            delete window.__prismDomSubscriptions[id];
          }
        })();
        """
        _ = try? injectPrivilegedScript(handle: handle, script: script, origin: "prism://dom-mutation-unsub.js")
    }

    // MARK: - 9. `<video>` Timeline Extraction & Seek Control

    /// Extracts `<video>` playback state, loaded `TextTrack` subtitle cues, and chapter markers,
    /// emitting a `video_state` event over `__PRISM_BRIDGE_EVENT__:`.
    public func extractVideoTimeline(
        from handle: OpaquePointer,
        url: String? = nil
    ) throws {
        try assertAllowedForLiveDebug(handle: handle, explicitURL: url)
        try injectPrivilegedScript(
            handle: handle,
            script: Self.videoTimelineExtractScript,
            origin: "prism://video-timeline-extract.js"
        )
    }

    /// Seeks the page's primary `<video>` element to `seconds` (clamped to `[0, duration]`)
    /// and immediately emits the updated `video_state` snapshot.
    public func seekVideo(
        on handle: OpaquePointer,
        url: String? = nil,
        toSeconds seconds: Double
    ) throws {
        try assertAllowedForLiveDebug(handle: handle, explicitURL: url)
        guard seconds.isFinite, seconds >= 0.0 else {
            throw CefLiveDebugError.invalidArgument("Target seek time must be finite and >= 0.")
        }
        let targetLiteral = String(format: "%.3f", seconds)
        let script = """
        (function(){
          var videos=Array.prototype.slice.call(document.querySelectorAll('video'));
          var primary=null;var bestArea=-1;
          for(var i=0;i<videos.length;i++){
            var v=videos[i];var r=v.getBoundingClientRect();
            var area=Math.max(0,r.width)*Math.max(0,r.height);
            if(!v.paused && area>0){primary=v;break;}
            if(area>bestArea){bestArea=area;primary=v;}
          }
          if(!primary){
            console.debug('__PRISM_BRIDGE_EVENT__:'+JSON.stringify({
              kind:'video_state',has_video:false,title:String(document.title||''),
              page_url:String(window.location.href||''),current_time_seconds:0,
              duration_seconds:0,paused:true,playback_rate:1,subtitles:[],chapters:[],
              timestamp_ms:Date.now()
            }));
            return;
          }
          var dur=(Number.isFinite(primary.duration)&&primary.duration>0)?primary.duration:0;
          var target=\(targetLiteral);
          if(dur>0 && target>dur){target=dur;}
          primary.currentTime=target;
          console.debug('__PRISM_BRIDGE_EVENT__:'+JSON.stringify({
            kind:'video_state',has_video:true,title:String(document.title||''),
            page_url:String(window.location.href||''),
            current_time_seconds:Number(primary.currentTime||0),
            duration_seconds:dur,paused:Boolean(primary.paused),
            playback_rate:Number(primary.playbackRate||1),
            subtitles:[],chapters:[],timestamp_ms:Date.now()
          }));
        })();
        """
        try injectPrivilegedScript(handle: handle, script: script, origin: "prism://video-seek.js")
    }

    // MARK: - 10. Excerpt Highlight & Scroll Helper (Cross-Tab Citation Navigation)

    /// Scrolls the page to the first text node matching `excerpt` and renders a transient
    /// non-destructive highlight overlay (`[data-prism-remodel-node="1"]`) for 2.5 seconds.
    public func highlightAndScrollToExcerpt(
        on handle: OpaquePointer,
        url: String? = nil,
        excerpt: String
    ) throws {
        try assertAllowedForLiveDebug(handle: handle, explicitURL: url)
        let needle = excerpt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else {
            throw CefLiveDebugError.invalidArgument("excerpt must not be empty.")
        }
        let clipped = String(needle.prefix(160))
        let needleJSON = Self.encodeJSStringLiteral(clipped)
        let script = """
        (function(){
          var needle=\(needleJSON).toLowerCase();
          if(!needle||!document.body){return;}
          var walker=document.createTreeWalker(document.body,NodeFilter.SHOW_TEXT);
          var node=null;
          while((node=walker.nextNode())){
            var val=String(node.nodeValue||'');
            var idx=val.toLowerCase().indexOf(needle);
            if(idx>=0 && node.parentElement){
              var range=document.createRange();
              range.setStart(node,idx);
              range.setEnd(node,Math.min(val.length,idx+needle.length));
              node.parentElement.scrollIntoView({behavior:'smooth',block:'center'});
              var rect=range.getBoundingClientRect();
              if(rect.width>0&&rect.height>0){
                var box=document.createElement('div');
                box.setAttribute('data-prism-remodel-node','1');
                box.style.cssText='position:fixed;pointer-events:none;z-index:2147483646;'
                  +'background:rgba(255,214,10,0.34);border:2px solid rgba(255,159,10,0.9);'
                  +'border-radius:4px;transition:opacity 0.4s ease;'
                  +'left:'+rect.left+'px;top:'+rect.top+'px;width:'+rect.width+'px;height:'+rect.height+'px;';
                document.documentElement.appendChild(box);
                setTimeout(function(){box.style.opacity='0';},2100);
                setTimeout(function(){box.remove();},2600);
              }
              break;
            }
          }
        })();
        """
        try injectPrivilegedScript(handle: handle, script: script, origin: "prism://excerpt-highlight.js")
    }

    // MARK: - 11. Live Recorded Action Replay Execution (Watch-Me-Once)

    /// Executes a single recorded Watch-Me-Once interaction directly inside the live CEF tab host
    /// (`prism_cef_host_navigate` / `prism_cef_host_inject_user_script`), bypassing offline
    /// `PrismEngine` target lookup (`TargetNotFound`) while strictly double-checking Zero-AI
    /// domain blocks and rejecting redacted/sensitive fields.
    ///
    /// - Throws: `PrismError.ZeroAiDomain`, `CefLiveDebugError.hostTornDown`,
    ///           `CefLiveDebugError.invalidArgument`, or `CefLiveDebugError.injectionFailed`.
    @discardableResult
    public func executeLiveRecordedAction(
        on handle: OpaquePointer,
        currentURL: String,
        action: RecordedBrowserAction
    ) throws -> String {
        try assertAllowedForLiveDebug(handle: handle, explicitURL: currentURL)
        if let actionPageURL = action.pageURL,
           !actionPageURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           isZeroAiBlocked(url: actionPageURL)
        {
            throw PrismError.ZeroAiDomain(
                message: "Zero-AI domain protection blocked live replay action for \(actionPageURL)."
            )
        }
        guard !action.wasRedacted else {
            throw CefLiveDebugError.invalidArgument(
                "Refusing to execute redacted sensitive input step in live CEF tab."
            )
        }

        switch action.kind {
        case let .navigate(rawURL):
            guard let safeURL = ActionRecorderEngine.validateStrictHttpURL(rawURL) else {
                throw CefLiveDebugError.invalidArgument("Invalid or unsafe navigate URL: \(rawURL)")
            }
            if isZeroAiBlocked(url: safeURL) {
                throw PrismError.ZeroAiDomain(
                    message: "Zero-AI domain protection blocked live replay navigation to \(safeURL)."
                )
            }
            let navigated = safeURL.withCString { urlPtr in
                prism_cef_host_navigate(handle, urlPtr)
            }
            guard navigated else {
                throw CefLiveDebugError.injectionFailed("prism_cef_host_navigate rejected URL: \(safeURL)")
            }
            return "navigated:\(safeURL)"

        case let .click(nodeId, selector, label):
            guard nodeId > 0 else {
                throw CefLiveDebugError.invalidArgument("Invalid click nodeId: \(nodeId)")
            }
            let selectorJSON = Self.encodeJSStringLiteral(selector ?? "")
            let labelJSON = Self.encodeJSStringLiteral(label ?? "")
            let fallbackIndex = Int(nodeId) - 1
            let script = """
            (function(){
              var sel=\(selectorJSON);
              var label=\(labelJSON).trim().toLowerCase();
              var idx=\(fallbackIndex);
              var el=null;
              if(sel){try{el=document.querySelector(sel);}catch(_e){}}
              if(!el){
                var nodes=Array.prototype.slice.call(document.querySelectorAll('a,button,input,select,textarea,[role="button"],[tabindex]'));
                if(label){
                  for(var i=0;i<nodes.length;i++){
                    var n=nodes[i];
                    var txt=(String(n.getAttribute&&n.getAttribute('aria-label')||'')+' '+String(n.textContent||'')+' '+String(n.value||'')+' '+String(n.name||'')).trim().toLowerCase();
                    if(txt && txt.indexOf(label)>=0){el=n;break;}
                  }
                }
                if(!el && idx>=0 && idx<nodes.length){el=nodes[idx];}
              }
              if(!el){return;}
              try{el.scrollIntoView({behavior:'instant',block:'center',inline:'nearest'});}catch(_e){}
              try{if(typeof el.focus==='function'){el.focus();}}catch(_e){}
              if(typeof el.click==='function'){
                el.click();
              }else{
                el.dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true,view:window}));
              }
            })();
            """
            try injectPrivilegedScript(handle: handle, script: script, origin: "prism://live-replay-click.js")
            return "clicked:\(selector?.isEmpty == false ? selector! : "#\(nodeId)")"

        case let .type(nodeId, text, fieldName, inputType, isSensitive):
            guard nodeId > 0 else {
                throw CefLiveDebugError.invalidArgument("Invalid type nodeId: \(nodeId)")
            }
            guard !isSensitive,
                  !ActionRecorderEngine.isSensitiveField(fieldName: fieldName, inputType: inputType)
            else {
                throw CefLiveDebugError.invalidArgument(
                    "Refusing to fill sensitive field during live replay."
                )
            }
            let fieldJSON = Self.encodeJSStringLiteral(fieldName ?? "")
            let textJSON = Self.encodeJSStringLiteral(text)
            let fallbackIndex = Int(nodeId) - 1
            let script = """
            (function(){
              var field=\(fieldJSON).trim();
              var val=\(textJSON);
              var idx=\(fallbackIndex);
              var isSensitiveEl=function(e){
                if(!e){return false;}
                var t=String(e.type||'').toLowerCase();
                if(t==='password'){return true;}
                var ac=String(e.getAttribute&&e.getAttribute('autocomplete')||'').toLowerCase();
                if(/password|cc-|credit|one-time-code/.test(ac)){return true;}
                var meta=(String(e.name||'')+' '+String(e.id||'')+' '+String(e.getAttribute&&e.getAttribute('aria-label')||'')).toLowerCase();
                return /pass|pwd|passwd|cvv|cvc|card|credit|ssn|secret|token|otp|pin/.test(meta);
              };
              var el=null;
              if(field){
                try{el=document.querySelector(field);}catch(_e){}
                if(!el){
                  var inputs=Array.prototype.slice.call(document.querySelectorAll('input,textarea,[contenteditable="true"]'));
                  var fLow=field.toLowerCase();
                  for(var i=0;i<inputs.length;i++){
                    var cand=inputs[i];
                    var cName=String(cand.name||'').toLowerCase();
                    var cId=String(cand.id||'').toLowerCase();
                    var cAria=String(cand.getAttribute&&cand.getAttribute('aria-label')||'').toLowerCase();
                    if(cName===fLow||cId===fLow||cAria===fLow){el=cand;break;}
                  }
                }
              }
              if(!el){
                var allInputs=Array.prototype.slice.call(document.querySelectorAll('input:not([type="hidden"]):not([type="password"]),textarea,[contenteditable="true"]'));
                if(idx>=0 && idx<allInputs.length){el=allInputs[idx];}
                else if(document.activeElement && /^(input|textarea)$/i.test(String(document.activeElement.tagName||''))){el=document.activeElement;}
              }
              if(!el || isSensitiveEl(el)){return;}
              try{el.scrollIntoView({behavior:'instant',block:'center',inline:'nearest'});}catch(_e){}
              try{if(typeof el.focus==='function'){el.focus();}}catch(_e){}
              var tag=String(el.tagName||'').toLowerCase();
              if(tag==='input'||tag==='textarea'){
                var proto=tag==='textarea'?window.HTMLTextAreaElement.prototype:window.HTMLInputElement.prototype;
                var desc=Object.getOwnPropertyDescriptor(proto,'value');
                if(desc && typeof desc.set==='function'){desc.set.call(el,val);}else{el.value=val;}
              }else if(el.isContentEditable){
                el.textContent=val;
              }
              el.dispatchEvent(new Event('input',{bubbles:true}));
              el.dispatchEvent(new Event('change',{bubbles:true}));
            })();
            """
            try injectPrivilegedScript(handle: handle, script: script, origin: "prism://live-replay-type.js")
            return "typed:#\(nodeId)"

        case let .select(nodeId, value, label):
            guard nodeId > 0 else {
                throw CefLiveDebugError.invalidArgument("Invalid select nodeId: \(nodeId)")
            }
            let labelJSON = Self.encodeJSStringLiteral(label ?? "")
            let valJSON = Self.encodeJSStringLiteral(value)
            let fallbackIndex = Int(nodeId) - 1
            let script = """
            (function(){
              var lbl=\(labelJSON).trim();
              var val=\(valJSON);
              var idx=\(fallbackIndex);
              var el=null;
              if(lbl){try{el=document.querySelector(lbl);}catch(_e){}}
              if(!el){
                var selects=Array.prototype.slice.call(document.querySelectorAll('select'));
                if(lbl){
                  var lLow=lbl.toLowerCase();
                  for(var i=0;i<selects.length;i++){
                    var s=selects[i];
                    var meta=(String(s.name||'')+' '+String(s.id||'')+' '+String(s.getAttribute&&s.getAttribute('aria-label')||'')).toLowerCase();
                    if(meta.indexOf(lLow)>=0){el=s;break;}
                  }
                }
                if(!el && idx>=0 && idx<selects.length){el=selects[idx];}
              }
              if(!el || String(el.tagName||'').toLowerCase()!=='select'){return;}
              try{el.scrollIntoView({behavior:'instant',block:'center',inline:'nearest'});}catch(_e){}
              try{if(typeof el.focus==='function'){el.focus();}}catch(_e){}
              var matched=false;
              for(var j=0;j<el.options.length;j++){
                var opt=el.options[j];
                if(opt.value===val || String(opt.textContent||'').trim()===val){
                  el.value=opt.value;
                  matched=true;
                  break;
                }
              }
              if(!matched){el.value=val;}
              el.dispatchEvent(new Event('input',{bubbles:true}));
              el.dispatchEvent(new Event('change',{bubbles:true}));
            })();
            """
            try injectPrivilegedScript(handle: handle, script: script, origin: "prism://live-replay-select.js")
            return "selected:#\(nodeId)"

        case let .scroll(direction, amount):
            let clamped = max(1, min(amount, 50_000))
            let deltaY = (direction == .up) ? -Int(clamped) : Int(clamped)
            let script = """
            (function(){
              window.scrollBy({top:\(deltaY),left:0,behavior:'smooth'});
            })();
            """
            try injectPrivilegedScript(handle: handle, script: script, origin: "prism://live-replay-scroll.js")
            return "scrolled:\(direction.rawValue):\(clamped)"

        case let .pressKey(key):
            let cleanKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveKey = cleanKey.isEmpty ? "Enter" : cleanKey
            let keyJSON = Self.encodeJSStringLiteral(effectiveKey)
            let script = """
            (function(){
              var k=\(keyJSON);
              var target=document.activeElement||document.body||document.documentElement;
              if(!target){return;}
              var opts={key:k,code:k,bubbles:true,cancelable:true};
              var notCanceled=target.dispatchEvent(new KeyboardEvent('keydown',opts));
              target.dispatchEvent(new KeyboardEvent('keypress',opts));
              target.dispatchEvent(new KeyboardEvent('keyup',opts));
              if(k==='Enter' && notCanceled && target.form && typeof target.form.requestSubmit==='function'){
                try{target.form.requestSubmit();}catch(_e){}
              }
            })();
            """
            try injectPrivilegedScript(handle: handle, script: script, origin: "prism://live-replay-key.js")
            return "pressed:\(effectiveKey)"

        case let .wait(durationMs):
            let bounded = min(durationMs, ActionRecorderEngine.maxSingleWaitMs)
            return "waited:\(bounded)ms"

        case let .read(mode):
            return "read:\(mode.rawValue)"
        }
    }

    // MARK: - Internal Helpers

    private func injectPrivilegedScript(
        handle: OpaquePointer,
        script: String,
        origin: String
    ) throws {
        let ok = script.withCString { scriptPtr in
            origin.withCString { originPtr in
                prism_cef_host_inject_user_script(handle, scriptPtr, originPtr)
            }
        }
        guard ok else {
            throw CefLiveDebugError.injectionFailed("prism_cef_host_inject_user_script returned false for \(origin).")
        }
    }

    private func copySizedUTF8String(
        _ reader: (UnsafeMutablePointer<CChar>?, Int) -> Int
    ) -> String {
        let required = reader(nil, 0)
        guard required > 0 else { return "[]" }
        let capacity = required + 4096 + 1
        var buffer = [CChar](repeating: 0, count: capacity)
        _ = buffer.withUnsafeMutableBufferPointer { ptr in
            reader(ptr.baseAddress, ptr.count)
        }
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    private func decodeJSONArray<T: Decodable>(_ jsonString: String, as type: T.Type) throws -> [T] {
        guard let data = jsonString.data(using: .utf8) else {
            throw CefLiveDebugError.decodingFailed("Invalid UTF-8 JSON buffer.")
        }
        do {
            return try JSONDecoder().decode([T].self, from: data)
        } catch {
            throw CefLiveDebugError.decodingFailed(error.localizedDescription)
        }
    }

    private func withOptionalCString<R>(
        _ value: String?,
        _ body: (UnsafePointer<CChar>?) -> R
    ) -> R {
        if let value {
            return value.withCString { body($0) }
        }
        return body(nil)
    }

    private nonisolated static func encodeJSStringLiteral(_ value: String) -> String {
        if let data = try? JSONEncoder().encode(value),
           var encoded = String(data: data, encoding: .utf8)
        {
            encoded = encoded
                .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
                .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
            return encoded
        }
        return "\"\""
    }

    private nonisolated static func decodePageEvent(
        kind: PrismCefPageEventKind,
        payloadJSON: String
    ) -> CefPageEvent {
        guard let data = payloadJSON.data(using: .utf8) else {
            return .custom(rawJSON: payloadJSON)
        }
        let decoder = JSONDecoder()
        switch kind {
        case .selection:
            if let decoded = try? decoder.decode(CefSelectionEventPayload.self, from: data) {
                return .selection(decoded)
            }
        case .recorderAction:
            if let decoded = try? decoder.decode(CefRecorderActionPayload.self, from: data) {
                return .recorderAction(decoded)
            }
        case .domMutation:
            if let decoded = try? decoder.decode(CefDomMutationPayload.self, from: data) {
                return .domMutation(decoded)
            }
        case .videoState:
            if let decoded = try? decoder.decode(CefVideoStatePayload.self, from: data) {
                return .videoState(decoded)
            }
        case .custom:
            break
        @unknown default:
            break
        }
        return .custom(rawJSON: payloadJSON)
    }

    private nonisolated static func extractEventURL(from event: CefPageEvent) -> String? {
        switch event {
        case let .selection(payload): return payload.pageURL
        case let .recorderAction(payload): return payload.pageURL
        case let .domMutation(payload): return payload.pageURL
        case let .videoState(payload): return payload.pageURL
        case .custom: return nil
        }
    }

    // MARK: - Embedded Privileged Page Observer Scripts

    private static let selectionObserverInstallScript: String = """
    (function(){
      if(window.__prismSelectionObserver && typeof window.__prismSelectionObserver.dispose==='function'){
        window.__prismSelectionObserver.dispose();
      }
      var timer=null;
      var lastEmitted='';
      var isSensitiveEl=function(el){
        if(!el){return false;}
        var tag=String(el.tagName||'').toLowerCase();
        var type=String(el.type||'').toLowerCase();
        if(type==='password'){return true;}
        if(tag==='input'||tag==='textarea'){
          var meta=(String(el.name||'')+' '+String(el.id||'')+' '+String(el.autocomplete||'')).toLowerCase();
          if(/pass|pwd|cvv|cvc|card|cc-|ssn|secret|token|otp|pin/.test(meta)){return true;}
        }
        return false;
      };
      var emit=function(){
        timer=null;
        if(isSensitiveEl(document.activeElement)){return;}
        var sel=window.getSelection();
        if(!sel||sel.rangeCount===0){return;}
        var text=String(sel.toString()||'').trim();
        if(!text){return;}
        if(text.length>4000){text=text.slice(0,4000);}
        var range=sel.getRangeAt(0);
        var rect=range.getBoundingClientRect();
        if(rect.width<=0&&rect.height<=0){return;}
        var sig=text+'@'+Math.round(rect.left)+','+Math.round(rect.top);
        if(sig===lastEmitted){return;}
        lastEmitted=sig;
        console.debug('__PRISM_BRIDGE_EVENT__:'+JSON.stringify({
          kind:'selection',
          text:text,
          rect_x:Number(rect.left||0),
          rect_y:Number(rect.top||0),
          rect_width:Number(rect.width||0),
          rect_height:Number(rect.height||0),
          page_url:String(window.location.href||''),
          timestamp_ms:Date.now()
        }));
      };
      var schedule=function(){
        if(timer){clearTimeout(timer);}
        timer=setTimeout(emit,120);
      };
      document.addEventListener('mouseup',schedule,true);
      document.addEventListener('keyup',schedule,true);
      window.__prismSelectionObserver={
        dispose:function(){
          if(timer){clearTimeout(timer);timer=null;}
          document.removeEventListener('mouseup',schedule,true);
          document.removeEventListener('keyup',schedule,true);
        }
      };
    })();
    """

    private static let actionRecorderInstallScript: String = """
    (function(){
      if(window.__prismActionRecorder && typeof window.__prismActionRecorder.dispose==='function'){
        window.__prismActionRecorder.dispose();
      }
      var inputTimer=null;
      var scrollTimer=null;
      var isSensitiveEl=function(el){
        if(!el){return false;}
        var type=String(el.type||'').toLowerCase();
        if(type==='password'){return true;}
        var ac=String(el.getAttribute&&el.getAttribute('autocomplete')||'').toLowerCase();
        if(/password|cc-|credit|one-time-code/.test(ac)){return true;}
        var meta=(String(el.name||'')+' '+String(el.id||'')+' '+String(el.getAttribute&&el.getAttribute('aria-label')||'')+' '+String(el.placeholder||'')).toLowerCase();
        return /pass|pwd|passwd|cvv|cvc|card|credit|ssn|secret|token|otp|pin|auth/.test(meta);
      };
      var cssEscape=function(s){
        return String(s||'').replace(/([ #;?%&,.+*~':"!^$\\[\\]()=>|\\/\\\\@])/g,'\\\\$1');
      };
      var buildSelector=function(el){
        if(!el||!el.tagName){return '';}
        if(el.id){return '#'+cssEscape(el.id);}
        var testId=el.getAttribute&&el.getAttribute('data-testid');
        if(testId){return '[data-testid="'+cssEscape(testId)+'"]';}
        var name=el.getAttribute&&el.getAttribute('name');
        if(name){return el.tagName.toLowerCase()+'[name="'+cssEscape(name)+'"]';}
        var aria=el.getAttribute&&el.getAttribute('aria-label');
        if(aria&&aria.length<=64){return el.tagName.toLowerCase()+'[aria-label="'+cssEscape(aria)+'"]';}
        var parts=[];var cur=el;var depth=0;
        while(cur&&cur.nodeType===1&&depth<5){
          var tag=cur.tagName.toLowerCase();
          var idx=1;var sib=cur.previousElementSibling;
          while(sib){if(sib.tagName===cur.tagName){idx++;}sib=sib.previousElementSibling;}
          parts.unshift(tag+':nth-of-type('+idx+')');
          cur=cur.parentElement;depth++;
        }
        return parts.join(' > ');
      };
      var send=function(obj){
        obj.kind='recorder_action';
        obj.page_url=String(window.location.href||'');
        obj.timestamp_ms=Date.now();
        console.debug('__PRISM_BRIDGE_EVENT__:'+JSON.stringify(obj));
      };
      var onClick=function(e){
        var el=e.target&&e.target.closest?e.target.closest('a,button,input,select,textarea,[role="button"],[tabindex]')||e.target:e.target;
        if(!el||el.nodeType!==1){return;}
        send({
          action_type:'click',
          selector:buildSelector(el),
          tag_name:String(el.tagName||'').toLowerCase(),
          input_type:String(el.type||'').toLowerCase(),
          value:'',
          value_redacted:false,
          key:'',
          scroll_x:Number(window.scrollX||0),
          scroll_y:Number(window.scrollY||0)
        });
      };
      var emitInput=function(el,actionType){
        if(!el||el.nodeType!==1){return;}
        var sensitive=isSensitiveEl(el);
        var val=sensitive?'':String(el.value||'').slice(0,512);
        send({
          action_type:actionType,
          selector:buildSelector(el),
          tag_name:String(el.tagName||'').toLowerCase(),
          input_type:String(el.type||'').toLowerCase(),
          value:val,
          value_redacted:sensitive,
          key:'',
          scroll_x:Number(window.scrollX||0),
          scroll_y:Number(window.scrollY||0)
        });
      };
      var onInput=function(e){
        var el=e.target;
        if(inputTimer){clearTimeout(inputTimer);}
        inputTimer=setTimeout(function(){inputTimer=null;emitInput(el,'input');},300);
      };
      var onChange=function(e){
        var el=e.target;
        var tag=String(el&&el.tagName||'').toLowerCase();
        emitInput(el,tag==='select'?'select':'change');
      };
      var onKeyDown=function(e){
        var k=String(e.key||'');
        if(k!=='Enter'&&k!=='Escape'&&k!=='Tab'){return;}
        send({
          action_type:'keydown',
          selector:buildSelector(e.target),
          tag_name:String(e.target&&e.target.tagName||'').toLowerCase(),
          input_type:String(e.target&&e.target.type||'').toLowerCase(),
          value:'',
          value_redacted:false,
          key:k,
          scroll_x:Number(window.scrollX||0),
          scroll_y:Number(window.scrollY||0)
        });
      };
      var onScroll=function(){
        if(scrollTimer){return;}
        scrollTimer=setTimeout(function(){
          scrollTimer=null;
          send({
            action_type:'scroll',
            selector:'window',
            tag_name:'window',
            input_type:'',
            value:'',
            value_redacted:false,
            key:'',
            scroll_x:Number(window.scrollX||0),
            scroll_y:Number(window.scrollY||0)
          });
        },400);
      };
      document.addEventListener('click',onClick,true);
      document.addEventListener('input',onInput,true);
      document.addEventListener('change',onChange,true);
      document.addEventListener('keydown',onKeyDown,true);
      window.addEventListener('scroll',onScroll,true);
      window.__prismActionRecorder={
        dispose:function(){
          if(inputTimer){clearTimeout(inputTimer);inputTimer=null;}
          if(scrollTimer){clearTimeout(scrollTimer);scrollTimer=null;}
          document.removeEventListener('click',onClick,true);
          document.removeEventListener('input',onInput,true);
          document.removeEventListener('change',onChange,true);
          document.removeEventListener('keydown',onKeyDown,true);
          window.removeEventListener('scroll',onScroll,true);
        }
      };
    })();
    """

    private static let videoTimelineExtractScript: String = """
    (function(){
      var videos=Array.prototype.slice.call(document.querySelectorAll('video'));
      var primary=null;var bestArea=-1;
      for(var i=0;i<videos.length;i++){
        var v=videos[i];var r=v.getBoundingClientRect();
        var area=Math.max(0,r.width)*Math.max(0,r.height);
        if(!v.paused && area>0){primary=v;break;}
        if(area>bestArea){bestArea=area;primary=v;}
      }
      if(!primary){
        console.debug('__PRISM_BRIDGE_EVENT__:'+JSON.stringify({
          kind:'video_state',has_video:false,title:String(document.title||''),
          page_url:String(window.location.href||''),current_time_seconds:0,
          duration_seconds:0,paused:true,playback_rate:1,subtitles:[],chapters:[],
          timestamp_ms:Date.now()
        }));
        return;
      }
      var subtitles=[];
      var chapters=[];
      try{
        var tracks=primary.textTracks||[];
        for(var t=0;t<tracks.length;t++){
          var tr=tracks[t];
          if(!tr){continue;}
          var cues=tr.cues||[];
          for(var c=0;c<cues.length;c++){
            var cue=cues[c];
            var txt=String(cue.text||'').replace(/<[^>]+>/g,'').trim();
            if(!txt){continue;}
            if(tr.kind==='chapters'){
              if(chapters.length<200){
                chapters.push({title:txt.slice(0,160),start_seconds:Number(cue.startTime||0),end_seconds:Number(cue.endTime||0)});
              }
            }else if(tr.kind==='subtitles'||tr.kind==='captions'){
              if(subtitles.length<2000){
                subtitles.push({start_seconds:Number(cue.startTime||0),end_seconds:Number(cue.endTime||0),text:txt.slice(0,400)});
              }
            }
          }
        }
      }catch(_e){}
      if(chapters.length===0){
        try{
          var chapNodes=document.querySelectorAll('ytd-macro-markers-list-item-renderer,[data-chapter-time]');
          for(var j=0;j<chapNodes.length&&chapters.length<200;j++){
            var n=chapNodes[j];
            var rawTitle=String((n.querySelector&&n.querySelector('#details h4'))?n.querySelector('#details h4').textContent:(n.textContent||'')).trim();
            var timeEl=n.querySelector&&n.querySelector('#time');
            var rawTime=n.getAttribute('data-chapter-time')||(timeEl?String(timeEl.textContent||''):'');
            var parts=rawTime.trim().split(':').map(Number);
            var secs=NaN;
            if(parts.length===2&&parts.every(Number.isFinite)){secs=parts[0]*60+parts[1];}
            else if(parts.length===3&&parts.every(Number.isFinite)){secs=parts[0]*3600+parts[1]*60+parts[2];}
            if(Number.isFinite(secs)&&rawTitle){
              chapters.push({title:rawTitle.slice(0,160),start_seconds:secs});
            }
          }
        }catch(_e){}
      }
      var dur=(Number.isFinite(primary.duration)&&primary.duration>0)?primary.duration:0;
      console.debug('__PRISM_BRIDGE_EVENT__:'+JSON.stringify({
        kind:'video_state',
        has_video:true,
        title:String(document.title||''),
        page_url:String(window.location.href||''),
        current_time_seconds:Number(primary.currentTime||0),
        duration_seconds:dur,
        paused:Boolean(primary.paused),
        playback_rate:Number(primary.playbackRate||1),
        subtitles:subtitles,
        chapters:chapters,
        timestamp_ms:Date.now()
      }));
    })();
    """
}
