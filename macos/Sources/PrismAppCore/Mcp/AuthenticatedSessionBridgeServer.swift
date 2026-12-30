import AppKit
import CefBridge
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Network
import PrismCoreService
import PrismSecurity
import Security
import UniformTypeIdentifiers

// ============================================================================
// Project Prism for macOS — Authenticated Loopback Session Bridge Server
// ============================================================================
// Pure native macOS `Network.framework` (`NWListener`) HTTP/1.1 bridge bound
// strictly to `127.0.0.1` on an ephemeral port with a 64-hex random Bearer Token
// persisted atomically to `~/.prism/session_bridge.json` (0600, O_NOFOLLOW).
//
// Forwards Rust `prism-mcp` `AuthenticatedSessionBridgeClient` requests
// (`POST /bridge/v1/<action>`) to the live running `BrowserWindowController`
// tabs and `CefLiveDebugBridge`, enforcing Zero-AI domain blocking, Red-tier
// confirmation, and zero raw password/cookie access.

/// Snapshot of the running `AuthenticatedSessionBridgeServer` (never exposes raw token in `description`).
public struct SessionBridgeServerStatus: Sendable, Equatable {
    public let boundAddress: String
    public let baseURLString: String
    public let discoveryFilePath: String
    public let port: UInt16

    public init(boundAddress: String, baseURLString: String, discoveryFilePath: String, port: UInt16) {
        self.boundAddress = boundAddress
        self.baseURLString = baseURLString
        self.discoveryFilePath = discoveryFilePath
        self.port = port
    }
}

/// Errors surfaced while starting or binding `AuthenticatedSessionBridgeServer`.
public enum SessionBridgeServerError: Error, LocalizedError, Sendable, Equatable {
    case failedToCreateListener(String)
    case listenerFailed(String)
    case startupTimedOut
    case failedToWriteDiscoveryFile(String)
    case randomTokenGenerationFailed

    public var errorDescription: String? {
        switch self {
        case .failedToCreateListener(let detail):
            return "無法建立本機 Session Bridge 監聽器：\(detail)"
        case .listenerFailed(let detail):
            return "本機 Session Bridge 監聽失敗：\(detail)"
        case .startupTimedOut:
            return "本機 Session Bridge 啟動逾時。"
        case .failedToWriteDiscoveryFile(let detail):
            return "無法安全寫入 0600 Session Bridge 發現檔：\(detail)"
        case .randomTokenGenerationFailed:
            return "無法生成加密隨機 Bearer Token。"
        }
    }
}

/// Live browser window delegate backing `AuthenticatedSessionBridgeServer`.
@MainActor
public protocol SessionBridgeLiveDelegate: AnyObject {
    var activeBridgeWindowController: BrowserWindowController? { get }
}

/// Supported write modes for `POST /bridge/v1/editor_write`.
public enum EditorWriteMode: String, Sendable, Equatable, CaseIterable {
    case replaceAll = "replace_all"
    case insertAtCursor = "insert_at_cursor"
    case pasteClipboard = "paste_clipboard"
}

/// Supported image formats for `POST /bridge/v1/screenshot_viewport`.
public enum ViewportScreenshotFormat: String, Sendable, Equatable, CaseIterable {
    case jpeg
    case webp
    case png
}

/// Encoded viewport screenshot artifact returned by `AuthenticatedSessionBridgeServer.encodeViewportScreenshot`.
public struct EncodedViewportScreenshot: Sendable, Equatable {
    public let mimeType: String
    public let width: UInt32
    public let height: UInt32
    public let data: Data
    public let base64: String

    public init(mimeType: String, width: UInt32, height: UInt32, data: Data) {
        self.mimeType = mimeType
        self.width = width
        self.height = height
        self.data = data
        self.base64 = data.base64EncodedString()
    }
}

/// Recorded DOM mutation event captured from a live page for subscribed selectors.
public struct RecordedSessionDomEvent: Sendable, Equatable {
    public let targetID: String
    public let payload: CefDomMutationPayload
    public let observedAt: Date

    public init(targetID: String, payload: CefDomMutationPayload, observedAt: Date = Date()) {
        self.targetID = targetID
        self.payload = payload
        self.observedAt = observedAt
    }
}

/// Parsed metadata snapshot from a `0600` session bridge discovery JSON file on disk.
fileprivate struct DiscoveryFileSnapshot: Sendable {
    let url: String
    let token: String?
    let permissions: mode_t
}

/// Non-isolated connection & listener lifecycle guard guaranteeing clean teardown on `deinit`
/// and enforcing a hard concurrent-connection cap (`maxConcurrentConnections = 64`).
private final class SessionBridgeNetworkBox: @unchecked Sendable {
    static let maxConcurrentConnections = 64

    private let lock = NSLock()
    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var discoveryFileToCleanup: URL?
    private var ownedBaseURL: String?
    private var ownedToken: RedactedSecretValue?

    func install(
        listener newListener: NWListener,
        discoveryFile: URL?,
        boundBaseURL: String?,
        ownedToken newOwnedToken: RedactedSecretValue? = nil
    ) {
        stopAll()
        lock.lock()
        listener = newListener
        discoveryFileToCleanup = discoveryFile
        ownedBaseURL = boundBaseURL
        ownedToken = newOwnedToken
        lock.unlock()
    }

    func updateDiscoveryFile(
        _ url: URL?,
        boundBaseURL: String? = nil,
        ownedToken newOwnedToken: RedactedSecretValue? = nil
    ) {
        lock.lock()
        discoveryFileToCleanup = url
        if let boundBaseURL {
            ownedBaseURL = boundBaseURL
        }
        if let newOwnedToken {
            ownedToken = newOwnedToken
        }
        lock.unlock()
    }

    /// Tracks `connection` if below the concurrency cap; returns `false` when saturated.
    func tryTrack(_ connection: NWConnection) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard activeConnections.count < Self.maxConcurrentConnections else {
            return false
        }
        activeConnections[ObjectIdentifier(connection)] = connection
        return true
    }

    func untrack(_ connection: NWConnection) {
        lock.lock()
        activeConnections.removeValue(forKey: ObjectIdentifier(connection))
        lock.unlock()
    }

    func stopAll() {
        lock.lock()
        let currentListener = listener
        let currentConnections = Array(activeConnections.values)
        let cleanupURL = discoveryFileToCleanup
        let expectedBaseURL = ownedBaseURL
        let expectedToken = ownedToken
        listener = nil
        activeConnections.removeAll()
        discoveryFileToCleanup = nil
        ownedBaseURL = nil
        ownedToken = nil
        lock.unlock()

        // Ownership-checked cleanup BEFORE cancelling the listener so no newer live instance can
        // bind this port in the teardown window and have its discovery file deleted by an exiting process.
        if let cleanupURL,
           let expectedBaseURL,
           !expectedBaseURL.isEmpty,
           Self.isDiscoveryFileOwnedByInstance(
               at: cleanupURL,
               expectedBaseURL: expectedBaseURL,
               expectedToken: expectedToken
           )
        {
            try? FileManager.default.removeItem(at: cleanupURL)
        }

        currentListener?.cancel()
        for conn in currentConnections {
            conn.cancel()
        }
    }

    private static func isDiscoveryFileOwnedByInstance(
        at fileURL: URL,
        expectedBaseURL: String,
        expectedToken: RedactedSecretValue?
    ) -> Bool {
        guard let snapshot = AuthenticatedSessionBridgeServer.readDiscoveryFileSnapshot(at: fileURL) else {
            return false
        }
        guard snapshot.url == expectedBaseURL else {
            return false
        }
        if let expectedToken, let diskToken = snapshot.token {
            return AuthenticatedSessionBridgeServer.constantTimeEquals(
                diskToken,
                expectedToken.exposeUTF8String()
            )
        }
        return true
    }

    deinit {
        stopAll()
    }
}

/// Loopback-only (`127.0.0.1`) authenticated HTTP/1.1 server allowing Rust `prism-mcp-server`
/// to operate on live authenticated tabs inside `Prism.app` without ever touching raw passwords
/// or cookie databases.
@MainActor
public final class AuthenticatedSessionBridgeServer: ObservableObject {
    /// Process-wide shared session bridge wired by `PrismAppDelegate` and `SettingsViewModel`.
    public static let shared = AuthenticatedSessionBridgeServer()

    public nonisolated static let maxRequestBytes = 4 * 1024 * 1024
    public nonisolated static let maxRecordedDomEvents = 200
    public nonisolated static let maxConcurrentConnections = SessionBridgeNetworkBox.maxConcurrentConnections
    public nonisolated static let connectionReadTimeoutSeconds: TimeInterval = 10.0
    public nonisolated static let maxEditorWriteBytes = 512 * 1024
    public nonisolated static let defaultWaitForTimeoutMs: UInt64 = 5_000
    public nonisolated static let minWaitForTimeoutMs: UInt64 = 50
    public nonisolated static let maxWaitForTimeoutMs: UInt64 = 15_000
    public nonisolated static let waitForPollIntervalMs: UInt64 = 100
    public nonisolated static let maxScreenshotOutputBytes = 2 * 1024 * 1024
    public nonisolated static let remoteRedActionTimeoutSeconds: TimeInterval = 30.0

    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var boundAddress: String?
    @Published public private(set) var discoveryFilePath: String?
    @Published public private(set) var activeSubscriptionCount: Int = 0

    /// Primary provider returning the active live (non-incognito) `BrowserWindowController`.
    public weak var liveDelegate: SessionBridgeLiveDelegate?
    /// Closure alternative to `liveDelegate` (convenient for `PrismAppDelegate` and tests).
    public var activeWindowProvider: (@MainActor () -> BrowserWindowController?)?
    /// Injectable confirmation handler for mandatory remote Red-tier native `NSPanel` approval (PRD §5.7).
    /// When `nil`, presents the real AppKit `RedActionConfirmationPresenter` (`NSPanel`) with fail-closed timeout.
    public var remoteRedActionConfirmationHandler: (@MainActor (RedActionPrompt) -> Bool)?
    /// Optional override returning the authoritative `OraAIConfigStore` (defaults to the active window's store).
    public var oraAIConfigStoreProvider: (@MainActor () -> OraAIConfigStore)?

    /// Chronological prompts presented for mandatory remote Red-tier confirmations (audit & testing).
    public private(set) var remoteRedActionPrompts: [RedActionPrompt] = []
    /// Number of high-risk / remote actions auto-approved under Dual Zero-AI Security Test Mode (all audited).
    public private(set) var securityTestBypassedActionCount: Int = 0

    /// Bounded recent DOM mutation events pushed by live tabs via `CefLiveDebugBridge`.
    public private(set) var recentDomEvents: [RecordedSessionDomEvent] = []

    /// Active DOM subscription registry keyed by `subscription_id`.
    private var domSubscriptions: [String: (targetID: String, selector: String, textContains: String?, debounceMs: Int, createdAtMs: UInt64)] = [:]
    private var nextSubscriptionSeq: UInt64 = 1
    private var nextRemotePromptSeq: UInt64 = 1
    private var observedAxTreeRevByTarget: [String: UInt64] = [:]
    private lazy var defaultRemoteRedActionPresenter = RedActionConfirmationPresenter(
        timeout: Self.remoteRedActionTimeoutSeconds,
        driver: .nativeModalPanel
    )

    private var activeBearerToken: RedactedSecretValue?
    private var activeDiscoveryFileURL: URL?
    private var activeBaseURLString: String?
    private let networkBox = SessionBridgeNetworkBox()
    private let listenerQueue = DispatchQueue(label: "com.projectprism.session-bridge.nw", qos: .userInitiated)

    public init() {}

    /// Default canonical `0600` discovery file path matching Rust `crates/prism-mcp/src/session_bridge.rs`.
    public static func defaultDiscoveryFileURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".prism", isDirectory: true)
            .appendingPathComponent("session_bridge.json", isDirectory: false)
    }

    /// Exposes the active bearer token wrapped in `RedactedSecretValue` for in-process verification/testing.
    public var redactedBearerToken: RedactedSecretValue? {
        activeBearerToken
    }

    /// Starts the loopback-only HTTP server on `127.0.0.1:<port>` (0 = ephemeral port), generates
    /// a fresh 64-hex cryptographic Bearer Token, and atomically writes the `0600` discovery JSON file.
    @discardableResult
    public func start(
        port: UInt16 = 0,
        discoveryFileURL: URL? = nil
    ) async throws -> SessionBridgeServerStatus {
        stop()

        let tokenString = try Self.generateRandomHexToken(byteCount: 32)
        let redactedToken = RedactedSecretValue(utf8String: tokenString)
        let targetDiscoveryURL = discoveryFileURL ?? Self.defaultDiscoveryFileURL()

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let nwPort: NWEndpoint.Port = (port == 0) ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)

        let listener: NWListener
        do {
            listener = try NWListener(using: params)
        } catch {
            throw SessionBridgeServerError.failedToCreateListener(error.localizedDescription)
        }

        let tokenForRequests = redactedToken
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor [weak self] in
                self?.handleIncomingConnection(connection, expectedToken: tokenForRequests)
            }
        }

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = LockedFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let assigned = listener.port?.rawValue, assigned > 0 {
                        if resumed.trySet() {
                            continuation.resume(returning: assigned)
                        }
                    } else if resumed.trySet() {
                        continuation.resume(throwing: SessionBridgeServerError.listenerFailed("無法取得系統分配埠號"))
                    }
                case .failed(let err):
                    if resumed.trySet() {
                        continuation.resume(throwing: SessionBridgeServerError.listenerFailed(err.localizedDescription))
                    }
                case .cancelled:
                    if resumed.trySet() {
                        continuation.resume(throwing: SessionBridgeServerError.listenerFailed("監聽器已取消"))
                    }
                default:
                    break
                }
            }

            listener.start(queue: listenerQueue)

            listenerQueue.asyncAfter(deadline: .now() + 5.0) {
                if resumed.trySet() {
                    listener.cancel()
                    continuation.resume(throwing: SessionBridgeServerError.startupTimedOut)
                }
            }
        }

        let boundAddr = "127.0.0.1:\(boundPort)"
        let baseURL = "http://\(boundAddr)"

        do {
            try Self.writeDiscoveryFileAtomically(
                urlString: baseURL,
                token: tokenString,
                to: targetDiscoveryURL
            )
        } catch {
            listener.cancel()
            throw error
        }

        networkBox.install(
            listener: listener,
            discoveryFile: targetDiscoveryURL,
            boundBaseURL: baseURL,
            ownedToken: redactedToken
        )
        activeBearerToken = redactedToken
        activeDiscoveryFileURL = targetDiscoveryURL
        activeBaseURLString = baseURL
        boundAddress = boundAddr
        discoveryFilePath = targetDiscoveryURL.path
        isRunning = true

        return SessionBridgeServerStatus(
            boundAddress: boundAddr,
            baseURLString: baseURL,
            discoveryFilePath: targetDiscoveryURL.path,
            port: boundPort
        )
    }

    /// Stops the server, cancels active connections, and deletes the ephemeral `0600` discovery file
    /// only if the file on disk still belongs to this server instance.
    public func stop() {
        networkBox.stopAll()
        activeBearerToken = nil
        activeDiscoveryFileURL = nil
        activeBaseURLString = nil
        boundAddress = nil
        discoveryFilePath = nil
        domSubscriptions.removeAll()
        observedAxTreeRevByTarget.removeAll()
        activeSubscriptionCount = 0
        isRunning = false
    }

    /// Self-heals the `0600` discovery JSON file on disk whenever this server is actively running.
    ///
    /// If the file was deleted externally, overwritten with a mismatched URL/token, replaced by a
    /// non-regular file, or had its permissions weakened from `0600`, atomically rewrites it with
    /// this live instance's `url` and `token`.
    ///
    /// - Returns: `true` if the server is running and the discovery file is verified or restored on disk;
    ///   `false` if the server is stopped or disk restoration failed.
    @discardableResult
    public func ensureDiscoveryFilePresentIfRunning() -> Bool {
        guard isRunning,
              let token = activeBearerToken,
              let baseURL = activeBaseURLString,
              !baseURL.isEmpty,
              let discoveryURL = activeDiscoveryFileURL
        else {
            return false
        }

        let expectedToken = token.exposeUTF8String()
        if let snapshot = Self.readDiscoveryFileSnapshot(at: discoveryURL),
           snapshot.permissions == mode_t(0o600),
           snapshot.url == baseURL,
           let diskToken = snapshot.token,
           Self.constantTimeEquals(diskToken, expectedToken)
        {
            return true
        }

        do {
            try Self.writeDiscoveryFileAtomically(
                urlString: baseURL,
                token: expectedToken,
                to: discoveryURL
            )
            return true
        } catch {
            return false
        }
    }

    /// Records a DOM mutation event forwarded from a live tab via `CefLiveDebugBridge`.
    /// Immediately revokes all subscriptions for `targetID` if the event originated from a Zero-AI domain.
    public func recordDomMutationEvent(_ payload: CefDomMutationPayload, targetID: String) {
        guard domSubscriptions[payload.subscriptionID] != nil else { return }
        if !payload.pageURL.isEmpty,
           let windowController = resolveActiveWindowController(),
           windowController.dualTargetCdpBridge.isZeroAiBlocked(url: payload.pageURL)
        {
            _ = revokeDomSubscriptions(
                forTargetID: targetID,
                cefHandle: windowController.dualTargetCdpBridge.hostProvider?.cefHostHandle(for: targetID),
                debugBridge: windowController.cefLiveDebugBridge
            )
            return
        }
        let sanitizedSummary = Self.redactInlineCredentials(in: payload.summary)
        let sanitizedPayload = CefDomMutationPayload(
            subscriptionID: payload.subscriptionID,
            selector: payload.selector,
            summary: sanitizedSummary,
            addedCount: payload.addedCount,
            removedCount: payload.removedCount,
            attributeName: payload.attributeName,
            pageURL: payload.pageURL,
            timestampMs: payload.timestampMs
        )
        recentDomEvents.append(RecordedSessionDomEvent(targetID: targetID, payload: sanitizedPayload))
        if recentDomEvents.count > Self.maxRecordedDomEvents {
            recentDomEvents.removeFirst(recentDomEvents.count - Self.maxRecordedDomEvents)
        }
    }

    /// Revokes all active DOM subscriptions bound to `targetID` (e.g. when a tab navigates into a
    /// Zero-AI sensitive domain or closes), detaching page-side `MutationObserver` hooks when live.
    @discardableResult
    public func revokeDomSubscriptions(
        forTargetID targetID: String,
        cefHandle: OpaquePointer? = nil,
        debugBridge: CefLiveDebugBridge? = nil
    ) -> Int {
        let matchingIDs = domSubscriptions
            .filter { $0.value.targetID == targetID }
            .map(\.key)
        guard !matchingIDs.isEmpty else { return 0 }

        for subID in matchingIDs {
            domSubscriptions.removeValue(forKey: subID)
            if let cefHandle, let debugBridge {
                debugBridge.unsubscribeDomMutations(on: cefHandle, subscriptionID: subID)
            }
        }
        activeSubscriptionCount = domSubscriptions.count
        return matchingIDs.count
    }

    // MARK: - Connection & HTTP/1.1 Framing

    private func handleIncomingConnection(
        _ connection: NWConnection,
        expectedToken: RedactedSecretValue
    ) {
        guard networkBox.tryTrack(connection) else {
            connection.start(queue: listenerQueue)
            Self.sendHTTPResponse(
                on: connection,
                statusCode: 503,
                reason: "Service Unavailable",
                jsonObject: ["error_code": "ERR_INTERNAL", "message": "Session bridge concurrent connection limit reached"]
            ) {}
            return
        }

        let completed = LockedFlag()
        let timeoutBox = TimeoutWorkBox()
        timeoutBox.schedule(on: listenerQueue, after: Self.connectionReadTimeoutSeconds) { [weak self] in
            guard completed.trySet() else { return }
            Self.sendHTTPResponse(
                on: connection,
                statusCode: 408,
                reason: "Request Timeout",
                jsonObject: ["error_code": "ERR_INTERNAL", "message": "Session bridge request read timed out"]
            ) { [weak self] in
                self?.networkBox.untrack(connection)
            }
        }

        connection.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state {
                timeoutBox.cancel()
                self?.networkBox.untrack(connection)
            } else if case .failed = state {
                timeoutBox.cancel()
                self?.networkBox.untrack(connection)
            }
        }
        connection.start(queue: listenerQueue)
        readHTTPRequest(
            from: connection,
            buffer: Data(),
            expectedToken: expectedToken,
            completed: completed,
            timeoutBox: timeoutBox
        )
    }

    private nonisolated func readHTTPRequest(
        from connection: NWConnection,
        buffer existing: Data,
        expectedToken: RedactedSecretValue,
        completed: LockedFlag,
        timeoutBox: TimeoutWorkBox
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, isComplete, error in
            guard let self else {
                timeoutBox.cancel()
                connection.cancel()
                return
            }

            var accumulated = existing
            if let chunk, !chunk.isEmpty {
                accumulated.append(chunk)
            }

            if accumulated.count > Self.maxRequestBytes {
                guard completed.trySet() else { return }
                timeoutBox.cancel()
                Self.sendHTTPResponse(
                    on: connection,
                    statusCode: 413,
                    reason: "Payload Too Large",
                    jsonObject: ["error_code": "ERR_INTERNAL", "message": "Request payload exceeds limit"]
                ) { [weak self] in
                    self?.networkBox.untrack(connection)
                }
                return
            }

            switch Self.tryParseHTTPRequest(from: accumulated) {
            case .parsed(let parsed):
                guard completed.trySet() else { return }
                timeoutBox.cancel()
                Task { @MainActor [weak self] in
                    guard let self else {
                        connection.cancel()
                        return
                    }
                    let (status, reason, bodyObject) = await self.dispatchParsedRequest(
                        parsed,
                        expectedToken: expectedToken
                    )
                    Self.sendHTTPResponse(
                        on: connection,
                        statusCode: status,
                        reason: reason,
                        jsonObject: bodyObject
                    ) { [weak self] in
                        self?.networkBox.untrack(connection)
                    }
                }
                return

            case .rejected(let statusCode, let reason, let message):
                guard completed.trySet() else { return }
                timeoutBox.cancel()
                Self.sendHTTPResponse(
                    on: connection,
                    statusCode: statusCode,
                    reason: reason,
                    jsonObject: ["error_code": "ERR_INTERNAL", "message": message]
                ) { [weak self] in
                    self?.networkBox.untrack(connection)
                }
                return

            case .incomplete:
                if error != nil || isComplete {
                    guard completed.trySet() else { return }
                    timeoutBox.cancel()
                    Self.sendHTTPResponse(
                        on: connection,
                        statusCode: 400,
                        reason: "Bad Request",
                        jsonObject: ["error_code": "ERR_INTERNAL", "message": "Malformed or truncated HTTP request"]
                    ) { [weak self] in
                        self?.networkBox.untrack(connection)
                    }
                    return
                }

                self.readHTTPRequest(
                    from: connection,
                    buffer: accumulated,
                    expectedToken: expectedToken,
                    completed: completed,
                    timeoutBox: timeoutBox
                )
            }
        }
    }

    private struct ParsedHTTPRequest: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private enum HTTPParseOutcome: Sendable {
        case incomplete
        case parsed(ParsedHTTPRequest)
        case rejected(statusCode: Int, reason: String, message: String)
    }

    private nonisolated static func tryParseHTTPRequest(from data: Data) -> HTTPParseOutcome {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        guard let sepRange = data.range(of: separator) else {
            return .incomplete
        }

        let headerData = data[..<sepRange.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return .rejected(statusCode: 400, reason: "Bad Request", message: "Non-UTF8 HTTP headers")
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return .rejected(statusCode: 400, reason: "Bad Request", message: "Missing HTTP request line")
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else {
            return .rejected(statusCode: 400, reason: "Bad Request", message: "Malformed HTTP/1.1 request line")
        }

        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1])
        let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath

        var headers: [String: String] = [:]
        var sawContentLength = false
        var contentLength = 0

        for line in lines.dropFirst() {
            guard !line.isEmpty else { continue }
            guard let colon = line.firstIndex(of: ":") else {
                return .rejected(statusCode: 400, reason: "Bad Request", message: "Malformed HTTP header line")
            }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else {
                return .rejected(statusCode: 400, reason: "Bad Request", message: "Empty HTTP header name")
            }

            // Anti-Request-Smuggling: strictly forbid Transfer-Encoding.
            if key == "transfer-encoding" {
                return .rejected(
                    statusCode: 400,
                    reason: "Bad Request",
                    message: "Transfer-Encoding header is not allowed on local session bridge"
                )
            }

            // Anti-Request-Smuggling: strictly forbid duplicate, negative, non-numeric, or oversized Content-Length.
            if key == "content-length" {
                if sawContentLength {
                    return .rejected(
                        statusCode: 400,
                        reason: "Bad Request",
                        message: "Duplicate Content-Length header rejected"
                    )
                }
                sawContentLength = true
                guard !val.isEmpty,
                      val.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }),
                      let parsedLen = Int(val)
                else {
                    return .rejected(
                        statusCode: 400,
                        reason: "Bad Request",
                        message: "Invalid Content-Length header value"
                    )
                }
                if parsedLen > Self.maxRequestBytes {
                    return .rejected(
                        statusCode: 413,
                        reason: "Payload Too Large",
                        message: "Request Content-Length exceeds maximum allowed size"
                    )
                }
                contentLength = parsedLen
            }

            if key == "host" && headers["host"] != nil {
                return .rejected(
                    statusCode: 400,
                    reason: "Bad Request",
                    message: "Duplicate Host header rejected"
                )
            }

            headers[key] = val
        }

        let bodyStart = sepRange.upperBound
        let availableBodyBytes = data.count - bodyStart
        if availableBodyBytes < contentLength {
            return .incomplete
        }
        if availableBodyBytes > contentLength {
            return .rejected(
                statusCode: 400,
                reason: "Bad Request",
                message: "Unexpected trailing bytes beyond Content-Length"
            )
        }

        let bodySlice = data[bodyStart..<(bodyStart + contentLength)]
        return .parsed(
            ParsedHTTPRequest(
                method: method,
                path: path,
                headers: headers,
                body: Data(bodySlice)
            )
        )
    }

    private nonisolated static func sendHTTPResponse(
        on connection: NWConnection,
        statusCode: Int,
        reason: String,
        jsonObject: [String: Any],
        onComplete: @escaping @Sendable () -> Void
    ) {
        let bodyData = (try? JSONSerialization.data(withJSONObject: jsonObject, options: [])) ?? Data("{}".utf8)
        let header = "HTTP/1.1 \(statusCode) \(reason)\r\n"
            + "Content-Type: application/json; charset=utf-8\r\n"
            + "Content-Length: \(bodyData.count)\r\n"
            + "Cache-Control: no-store\r\n"
            + "Connection: close\r\n\r\n"
        var wire = Data(header.utf8)
        wire.append(bodyData)

        connection.send(content: wire, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
            onComplete()
        })
    }

    // MARK: - Authenticated Endpoint Dispatch

    private func dispatchParsedRequest(
        _ req: ParsedHTTPRequest,
        expectedToken: RedactedSecretValue
    ) async -> (Int, String, [String: Any]) {
        // 1. Mandatory Host header & DNS Rebinding defense (missing -> 400, non-loopback -> 403).
        guard let hostHeader = req.headers["host"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !hostHeader.isEmpty
        else {
            return (400, "Bad Request", [
                "error_code": "ERR_INTERNAL",
                "message": "Missing mandatory Host header",
            ])
        }
        guard Self.isStrictLoopbackHostHeader(hostHeader) else {
            return (403, "Forbidden", [
                "error_code": "ERR_INTERNAL",
                "message": "Non-loopback Host header rejected",
            ])
        }

        // 1b. Cross-Origin defense: if Origin header is present, it MUST be a strict loopback origin.
        if let originHeader = req.headers["origin"] {
            guard Self.isStrictLoopbackOriginHeader(originHeader) else {
                return (403, "Forbidden", [
                    "error_code": "ERR_INTERNAL",
                    "message": "Non-loopback Origin header rejected",
                ])
            }
        }

        // 2. Constant-time Bearer Token verification.
        guard let authHeader = req.headers["authorization"],
              authHeader.hasPrefix("Bearer ")
        else {
            return (401, "Unauthorized", [
                "error_code": "ERR_INTERNAL",
                "message": "Missing Authorization Bearer token",
            ])
        }
        let presentedToken = String(authHeader.dropFirst("Bearer ".count)).trimmingCharacters(in: .whitespaces)
        guard Self.constantTimeEquals(presentedToken, expectedToken.exposeUTF8String()) else {
            return (401, "Unauthorized", [
                "error_code": "ERR_INTERNAL",
                "message": "Invalid Bearer token",
            ])
        }

        guard req.method == "POST" else {
            return (405, "Method Not Allowed", [
                "error_code": "ERR_INTERNAL",
                "message": "Session bridge accepts POST only",
            ])
        }

        let prefix = "/bridge/v1/"
        guard req.path.hasPrefix(prefix) else {
            return (404, "Not Found", [
                "error_code": "ERR_INTERNAL",
                "message": "Unknown session bridge route: \(req.path)",
            ])
        }
        let action = String(req.path.dropFirst(prefix.count))

        let jsonBody: [String: Any]
        if req.body.isEmpty {
            jsonBody = [:]
        } else if let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any] {
            jsonBody = obj
        } else {
            return (400, "Bad Request", [
                "error_code": "ERR_INTERNAL",
                "message": "Invalid JSON body",
            ])
        }

        let isRemoteRequest: Bool
        do {
            isRemoteRequest = try Self.resolveIsRemoteRequest(headers: req.headers, body: jsonBody)
        } catch {
            let mapped = Self.mapErrorToToolPayload(error)
            return (mapped.statusCode, mapped.reason, [
                "error_code": mapped.errorCode,
                "message": mapped.message,
            ])
        }

        guard let windowController = resolveActiveWindowController() else {
            return (503, "Service Unavailable", [
                "error_code": "ERR_TARGET_NOT_FOUND",
                "message": "No active non-incognito Prism browser window available",
            ])
        }

        do {
            let result = try await handleBridgeAction(
                action,
                body: jsonBody,
                isRemoteRequest: isRemoteRequest,
                windowController: windowController
            )
            return (200, "OK", result)
        } catch {
            let mapped = Self.mapErrorToToolPayload(error)
            return (mapped.statusCode, mapped.reason, [
                "error_code": mapped.errorCode,
                "message": mapped.message,
            ])
        }
    }

    private func resolveActiveWindowController() -> BrowserWindowController? {
        if let provided = activeWindowProvider?(), !provided.isIncognito {
            return provided
        }
        if let delegated = liveDelegate?.activeBridgeWindowController, !delegated.isIncognito {
            return delegated
        }
        return nil
    }

    // MARK: - 15 Bridge Action Handlers

    private func handleBridgeAction(
        _ action: String,
        body: [String: Any],
        isRemoteRequest: Bool,
        windowController: BrowserWindowController
    ) async throws -> [String: Any] {
        let bridge = windowController.dualTargetCdpBridge
        let debugBridge = windowController.cefLiveDebugBridge

        switch action {
        case "list_targets":
            let targets = try bridge.listTargets()
            let serialized: [[String: Any]] = targets.map { target in
                [
                    "target_id": target.targetId,
                    "kind": target.kind == .sidePanel ? "sidepanel" : "main_tab",
                    "url": target.url,
                    "title": target.title,
                    "is_active": target.isActive,
                    "is_zero_ai_blocked": target.isZeroAiBlocked,
                    "ai_read_enabled": target.aiReadEnabled,
                ]
            }
            return ["targets": serialized]

        case "read_page":
            let targetID = (body["target_id"] as? String) ?? DualTargetConstants.activeTabTargetID
            let modeRaw = (body["mode"] as? String)?.lowercased() ?? "axtree"
            let mode: ReadMode = (modeRaw == "reader") ? .reader : .axTree
            let deltaSinceRev = (body["delta_since_rev"] as? NSNumber)?.uint64Value
            let maxTokens = (body["max_tokens"] as? NSNumber)?.uint32Value ?? 2048

            let aiSource = isRemoteRequest ? "AI (Remote MCP)" : "AI (MCP)"
            let resp = try await bridge.readPageAsync(
                targetID: targetID,
                mode: mode,
                deltaSinceRev: deltaSinceRev,
                maxTokens: maxTokens
            )
            windowController.markTabUnderAiControl(targetID: resp.targetId, source: aiSource)
            observedAxTreeRevByTarget[resp.targetId] = resp.axtreeRev
            return [
                "target_id": resp.targetId,
                "axtree_rev": resp.axtreeRev,
                "content": resp.content,
                "estimated_tokens": resp.estimatedTokens,
                "is_delta": resp.isDelta,
            ]

        case "act":
            let targetID = (body["target_id"] as? String) ?? DualTargetConstants.activeTabTargetID
            let axtreeRev = (body["axtree_rev"] as? NSNumber)?.uint64Value ?? 0
            let actionRaw = (body["action"] as? String)?.lowercased() ?? ""
            guard let kind = Self.parseActionKind(actionRaw) else {
                throw PrismError.DslStaticCheckFailed(message: "Unknown action kind: \(actionRaw)")
            }
            let nodeID = (body["node_id"] as? NSNumber)?.uint32Value
            let value = body["value"] as? String
            let sourceOrigin = body["source_origin"] as? String
            let elementLabel = body["element_label"] as? String
            let inputType = body["input_type"] as? String
            let httpMethod = body["http_method"] as? String
            let explicitVisualPoint: CGPoint? = {
                if let x = (body["x"] as? NSNumber)?.doubleValue,
                   let y = (body["y"] as? NSNumber)?.doubleValue
                {
                    return CGPoint(x: x, y: y)
                }
                return nil
            }()

            if isRemoteRequest {
                let snapshot = bridge.resolveTargetSnapshot(for: targetID)
                if let snapshot {
                    if snapshot.kind == .sidePanel && !snapshot.aiReadEnabled {
                        throw PrismError.SidePanelAiDisabled(
                            message: "SidePanel AI actions are disabled while Allow AI Read is off"
                        )
                    }
                    if bridge.isZeroAiBlocked(url: snapshot.url) {
                        throw PrismError.ZeroAiDomain(
                            message: "Target URL \(snapshot.url) is blocked by Zero-AI policy"
                        )
                    }
                    if kind == .navigate,
                       let dest = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !dest.isEmpty,
                       dest.lowercased() != "about:blank",
                       bridge.isZeroAiBlocked(url: dest)
                    {
                        throw PrismError.ZeroAiDomain(
                            message: "Destination URL \(dest) is blocked by Zero-AI policy"
                        )
                    }
                }
                let effectiveTargetURL = (kind == .navigate ? value : nil) ?? snapshot?.url ?? ""
                let risk = Self.evaluateRemoteActRedRisk(
                    action: kind,
                    targetURL: effectiveTargetURL,
                    targetPane: snapshot?.kind ?? (targetID == DualTargetConstants.sidePanelTargetID ? .sidePanel : .mainTab),
                    elementLabel: elementLabel,
                    inputType: inputType,
                    httpMethod: httpMethod,
                    value: value,
                    sourceOrigin: sourceOrigin
                )
                let policy = windowController.coreService.getSecurityPolicy()
                let isDualZeroAiBypass = isDualZeroAiSecurityTestBypassActive(
                    policy: policy,
                    windowController: windowController
                )
                // BLK-04 (PRD §5.7): When local policy is relaxed (`!= .strict`, e.g. ExpertAutoApprove
                // or CriticalOnly), remote MCP `/act` callers omit DOM metadata (`element_label`/`input_type`)
                // and cannot safely prove an interactive action is non-Red. Fail-closed: force native
                // confirmation for EVERY non-scroll remote action under any non-strict policy,
                // EXCEPT when an authorized security tester explicitly turned OFF BOTH Zero-AI switches
                // via Touch ID (Dual Zero-AI Security Test Bypass, always logged to append-only Audit Log).
                let forceRelaxedPolicyConfirm = (policy.redActionPolicy != .strict) && (kind != .scroll)
                if risk.isRed || forceRelaxedPolicyConfirm {
                    if isDualZeroAiBypass {
                        try recordSecurityTestBypassAudit(
                            windowController: windowController,
                            targetDomain: Self.extractDomain(from: effectiveTargetURL),
                            actionSummary: "[Remote MCP /act] \(actionRaw) on \(effectiveTargetURL)",
                            isCrossOriginTaint: risk.isCrossOriginTaint
                        )
                    } else {
                        let fallbackLabel: String
                        if let nodeID {
                            fallbackLabel = "\(actionRaw) #\(nodeID)"
                        } else {
                            fallbackLabel = actionRaw
                        }
                        try enforceMandatoryRemoteRedConfirmation(
                            targetDomain: Self.extractDomain(from: effectiveTargetURL),
                            actionSummary: "[Remote MCP /act] \(actionRaw) on \(effectiveTargetURL)",
                            elementLabel: elementLabel ?? (risk.detectedReason.isEmpty ? fallbackLabel : risk.detectedReason),
                            sourceOrigin: risk.resolvedSourceOrigin,
                            isCrossOriginTaint: risk.isCrossOriginTaint
                        )
                    }
                }
            }

            // Direct support for opening a brand new tab when caller passes `@new_tab` / `new_tab`.
            if kind == .navigate && (targetID == "@new_tab" || targetID == "new_tab") {
                let rawDest = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !rawDest.isEmpty,
                      rawDest.utf8.count <= 2048,
                      !rawDest.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F })
                else {
                    throw PrismError.DslStaticCheckFailed(message: "Navigate requires a valid http:// or https:// URL")
                }
                if rawDest.lowercased() != "about:blank" {
                    guard let parsed = URLComponents(string: rawDest),
                          let scheme = parsed.scheme?.lowercased(),
                          (scheme == "http" || scheme == "https"),
                          let host = parsed.host, !host.isEmpty
                    else {
                        throw PrismError.DslStaticCheckFailed(message: "Navigate URL must use http:// or https://")
                    }
                    if bridge.isZeroAiBlocked(url: rawDest) {
                        throw PrismError.ZeroAiDomain(
                            message: "Destination URL \(rawDest) is blocked by Zero-AI policy"
                        )
                    }
                }
                // Non-intrusive invariant: AI-spawned tabs ALWAYS launch in the background
                // (`select: false`) and join the highlighted AI Control tab group without switching focus.
                let aiSource = isRemoteRequest ? "AI (Remote MCP)" : "AI (MCP)"
                let created = windowController.tabManager.createTab(url: rawDest, select: false)
                windowController.markTabUnderAiControl(targetID: created.targetID, source: aiSource)
                return [
                    "executed": true,
                    "evaluated_tier": Self.serializeRiskTier(.green),
                    "new_axtree_rev": UInt64(1),
                    "target_id": created.targetID,
                    "is_active": windowController.tabManager.selectedTabID == created.id,
                    "ai_grouped": true,
                    "message": "Opened background AI tab \(created.targetID) at \(created.url) without switching user focus",
                ]
            }

            let surfaceMetadata: ActionSurfaceMetadata? = (elementLabel != nil || inputType != nil || httpMethod != nil)
                ? ActionSurfaceMetadata(
                    elementLabel: elementLabel,
                    inputType: inputType,
                    httpMethod: httpMethod
                )
                : nil

            let aiSource = isRemoteRequest ? "AI (Remote MCP)" : "AI (MCP)"
            let result = try await bridge.executeActionAsync(
                ActionRequest(
                    targetId: targetID,
                    axtreeRev: axtreeRev,
                    action: kind,
                    nodeId: nodeID,
                    value: value,
                    sourceOrigin: sourceOrigin
                ),
                visualPoint: explicitVisualPoint,
                surfaceMetadata: surfaceMetadata
            )
            if let snapshot = bridge.resolveTargetSnapshot(for: targetID) {
                observedAxTreeRevByTarget[snapshot.targetID] = result.newAxtreeRev
                windowController.markTabUnderAiControl(targetID: snapshot.targetID, source: aiSource)
            }
            var out: [String: Any] = [
                "executed": result.executed,
                "evaluated_tier": Self.serializeRiskTier(result.evaluatedTier),
                "new_axtree_rev": result.newAxtreeRev,
            ]
            if let message = result.message {
                out["message"] = message
            }
            return out

        case "sidepanel_control":
            let cmdRaw = (body["action"] as? String)?.lowercased() ?? ""
            guard let command = Self.parseSidePanelCommand(cmdRaw) else {
                throw PrismError.DslStaticCheckFailed(message: "Unknown sidepanel action: \(cmdRaw)")
            }
            let url = body["url"] as? String
            let aiRead = try Self.parseStrictOptionalBool(body["ai_read_enabled"], fieldName: "ai_read_enabled")
            // CR-02 / SEC-01 (AGENTS.md §3.2.1): Human UI-only security/privacy boundary.
            // Fail-closed: MCP callers MUST NEVER enable SidePanel AI Read (`ai_read_enabled == true`)
            // or omit `ai_read_enabled == false` on `toggle_ai_read` (which could flip false -> true).
            if aiRead == true || (command == .toggleAiRead && aiRead != false) {
                throw PrismError.SidePanelAiDisabled(
                    message: "Enabling Side Panel AI read permission is restricted to native human UI (ERR_SIDEPANEL_AI_DISABLED)"
                )
            }
            let sidePanel = windowController.sidePanelController

            let state: SidePanelResult
            switch command {
            case .open:
                state = try sidePanel.open(
                    url: url,
                    layoutMode: .expanded,
                    aiReadEnabled: aiRead,
                    animated: false
                )
            case .close:
                sidePanel.close(animated: false)
                state = SidePanelResult(
                    isOpen: sidePanel.isVisible && sidePanel.hasLiveWebContents,
                    currentUrl: sidePanel.currentUrl,
                    aiReadEnabled: sidePanel.isAiReadEnabled
                )
            case .navigate:
                let targetURL = url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !targetURL.isEmpty else {
                    throw PrismError.DslStaticCheckFailed(message: "sidepanel_control navigate requires url")
                }
                if sidePanel.hasLiveWebContents {
                    var navState = try sidePanel.navigate(to: targetURL)
                    if aiRead == false && navState.aiReadEnabled {
                        navState = try sidePanel.setAiReadEnabled(false)
                    }
                    state = navState
                } else {
                    state = try sidePanel.open(
                        url: targetURL,
                        layoutMode: .expanded,
                        aiReadEnabled: aiRead,
                        animated: false
                    )
                }
            case .toggleAiRead:
                state = try sidePanel.setAiReadEnabled(false)
            }

            var out: [String: Any] = [
                "is_open": state.isOpen,
                "ai_read_enabled": state.aiReadEnabled,
            ]
            if let currentURL = state.currentUrl {
                out["current_url"] = currentURL
            }
            return out

        case "shields_control":
            let origin = (body["origin"] as? String) ?? ""
            guard !origin.isEmpty else {
                throw PrismError.TargetNotFound(message: "shields_control requires origin")
            }
            let modeRaw = (body["mode"] as? String)?.lowercased()
            let updated: Bool
            let effectiveMode: ShieldMode
            if let modeRaw, let parsed = Self.parseShieldMode(modeRaw) {
                windowController.coreService.setShieldMode(origin: origin, mode: parsed)
                effectiveMode = parsed
                updated = true
            } else {
                effectiveMode = windowController.coreService.getShieldMode(origin: origin)
                updated = false
            }
            return [
                "origin": origin,
                "mode": Self.serializeShieldMode(effectiveMode),
                "updated": updated,
            ]

        case "run_dsl":
            let source = (body["dsl_source"] as? String) ?? ""
            let maxSteps = UInt8(clamping: (body["max_steps"] as? NSNumber)?.intValue ?? 15)
            if isRemoteRequest {
                let activeURL = bridge.resolveTargetSnapshot(for: DualTargetConstants.activeTabTargetID)?.url ?? ""
                let dslRisk = Self.evaluateRemoteDslRedRisk(dslSource: source, activeTargetURL: activeURL)
                let policy = windowController.coreService.getSecurityPolicy()
                let isDualZeroAiBypass = isDualZeroAiSecurityTestBypassActive(
                    policy: policy,
                    windowController: windowController
                )
                // BLK-04 (PRD §5.7): Under non-strict policies (`ExpertAutoApprove` / `CriticalOnly`),
                // short DSL statements (e.g. `click #3;`) or stateful taint cannot be proven non-Red
                // without native confirmation. Fail-closed for any DSL script containing side effects,
                // EXCEPT under Touch ID-authorized Dual Zero-AI Security Test Bypass (always audited).
                let forceRelaxedPolicyConfirm = (policy.redActionPolicy != .strict)
                    && Self.dslContainsPotentialSideEffect(source)
                if dslRisk.isRed || forceRelaxedPolicyConfirm {
                    let reasonLabel = dslRisk.detectedReason.isEmpty
                        ? "dsl_side_effect_under_relaxed_policy"
                        : dslRisk.detectedReason
                    if isDualZeroAiBypass {
                        try recordSecurityTestBypassAudit(
                            windowController: windowController,
                            targetDomain: Self.extractDomain(from: dslRisk.targetURL),
                            actionSummary: "[Remote MCP /run_dsl] DSL script (\(reasonLabel))",
                            isCrossOriginTaint: dslRisk.isCrossOriginTaint
                        )
                    } else {
                        try enforceMandatoryRemoteRedConfirmation(
                            targetDomain: Self.extractDomain(from: dslRisk.targetURL),
                            actionSummary: "[Remote MCP /run_dsl] high-risk DSL script (\(reasonLabel))",
                            elementLabel: reasonLabel,
                            sourceOrigin: dslRisk.resolvedSourceOrigin,
                            isCrossOriginTaint: dslRisk.isCrossOriginTaint
                        )
                    }
                }
            }
            let results = try await bridge.runDslAsync(source: source, maxSteps: maxSteps)
            let serializedResults: [[String: Any]] = results.map { item in
                var entry: [String: Any] = [
                    "executed": item.executed,
                    "evaluated_tier": Self.serializeRiskTier(item.evaluatedTier),
                    "new_axtree_rev": item.newAxtreeRev,
                ]
                if let msg = item.message {
                    entry["message"] = msg
                }
                return entry
            }
            return [
                "steps_executed": results.count,
                "results": serializedResults,
            ]

        case "editor_write":
            return try await handleEditorWrite(
                body: body,
                isRemoteRequest: isRemoteRequest,
                windowController: windowController
            )

        case "wait_for":
            return try await handleWaitFor(
                body: body,
                isRemoteRequest: isRemoteRequest,
                windowController: windowController
            )

        case "read_console_and_errors":
            return try handleReadConsoleAndErrors(
                body: body,
                isRemoteRequest: isRemoteRequest,
                windowController: windowController
            )

        case "screenshot_viewport":
            return try await handleScreenshotViewport(
                body: body,
                isRemoteRequest: isRemoteRequest,
                windowController: windowController
            )

        case "open_tab":
            let rawURL = (body["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !rawURL.isEmpty,
                  rawURL.utf8.count <= 2048,
                  !rawURL.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F })
            else {
                throw PrismError.DslStaticCheckFailed(message: "open_tab requires a valid http:// or https:// url")
            }
            let lowerURL = rawURL.lowercased()
            if lowerURL != "about:blank" {
                guard let parsed = URLComponents(string: rawURL),
                      let scheme = parsed.scheme?.lowercased(),
                      (scheme == "http" || scheme == "https"),
                      let host = parsed.host, !host.isEmpty
                else {
                    throw PrismError.DslStaticCheckFailed(message: "open_tab url must use http:// or https:// with a valid host")
                }
            }
            if lowerURL != "about:blank" && bridge.isZeroAiBlocked(url: rawURL) {
                throw PrismError.ZeroAiDomain(
                    message: "Destination URL \(rawURL) is blocked by Zero-AI policy"
                )
            }
            // Non-intrusive invariant: AI-opened tabs ALWAYS launch in the background (`select: false`)
            // and automatically join the highlighted AI Control tab group so they never steal focus
            // or switch away from the user's active tab.
            _ = body["activate"] as? Bool
            if isRemoteRequest {
                let risk = Self.evaluateRemoteActRedRisk(
                    action: .navigate,
                    targetURL: rawURL,
                    targetPane: .mainTab,
                    elementLabel: nil,
                    inputType: nil,
                    httpMethod: nil,
                    value: rawURL,
                    sourceOrigin: nil
                )
                let policy = windowController.coreService.getSecurityPolicy()
                let isDualZeroAiBypass = isDualZeroAiSecurityTestBypassActive(
                    policy: policy,
                    windowController: windowController
                )
                let forceRelaxedPolicyConfirm = (policy.redActionPolicy != .strict)
                if risk.isRed || forceRelaxedPolicyConfirm {
                    if isDualZeroAiBypass {
                        try recordSecurityTestBypassAudit(
                            windowController: windowController,
                            targetDomain: Self.extractDomain(from: rawURL),
                            actionSummary: "[Remote MCP /open_tab] open new tab to \(rawURL)",
                            isCrossOriginTaint: risk.isCrossOriginTaint
                        )
                    } else {
                        try enforceMandatoryRemoteRedConfirmation(
                            targetDomain: Self.extractDomain(from: rawURL),
                            actionSummary: "[Remote MCP /open_tab] open new tab to \(rawURL)",
                            elementLabel: risk.detectedReason.isEmpty ? "open_tab" : risk.detectedReason,
                            sourceOrigin: risk.resolvedSourceOrigin,
                            isCrossOriginTaint: risk.isCrossOriginTaint
                        )
                    }
                }
            }
            let aiSource = isRemoteRequest ? "AI (Remote MCP)" : "AI (MCP)"
            let newTab = windowController.tabManager.createTab(url: rawURL, select: false)
            windowController.markTabUnderAiControl(targetID: newTab.targetID, source: aiSource)
            return [
                "target_id": newTab.targetID,
                "url": newTab.url,
                "title": newTab.title,
                "is_active": windowController.tabManager.selectedTabID == newTab.id,
                "ai_grouped": true,
            ]

        case "debug_console":
            let targetID = (body["target_id"] as? String) ?? DualTargetConstants.activeTabTargetID
            let levelRaw = (body["level"] as? String)?.lowercased() ?? "all"
            let limit = min(max((body["limit"] as? NSNumber)?.intValue ?? 50, 1), 200)
            let (handle, snapshot) = try resolveSafeDebugHost(targetID: targetID, windowController: windowController)
            windowController.markTabUnderAiControl(
                targetID: snapshot.targetID,
                source: isRemoteRequest ? "AI (Remote MCP)" : "AI (MCP)"
            )

            let minLevel: CefConsoleSeverity
            switch levelRaw {
            case "error": minLevel = .error
            case "warn", "warning": minLevel = .warning
            case "info", "log": minLevel = .info
            default: minLevel = .verbose
            }

            let logs = try debugBridge.fetchConsoleLogs(
                from: handle,
                url: snapshot.url,
                minLevel: minLevel,
                limit: limit
            )
            let entries: [[String: Any]] = logs.map { entry in
                let cleanMessage = Self.redactInlineCredentials(in: entry.message)
                let cleanSource = Self.redactInlineCredentials(in: entry.source)
                var dict: [String: Any] = [
                    "level": entry.level,
                    "message": cleanMessage,
                    "timestamp_ms": UInt64(max(0, entry.timestamp)),
                ]
                if !cleanSource.isEmpty {
                    dict["source"] = cleanSource
                }
                if entry.line > 0 {
                    dict["line"] = UInt32(entry.line)
                }
                return dict
            }
            return [
                "target_id": snapshot.targetID,
                "entries": entries,
                "truncated": entries.count >= limit,
            ]

        case "debug_network":
            let targetID = (body["target_id"] as? String) ?? DualTargetConstants.activeTabTargetID
            let limit = min(max((body["limit"] as? NSNumber)?.intValue ?? 50, 1), 200)
            let (handle, snapshot) = try resolveSafeDebugHost(targetID: targetID, windowController: windowController)
            windowController.markTabUnderAiControl(
                targetID: snapshot.targetID,
                source: isRemoteRequest ? "AI (Remote MCP)" : "AI (MCP)"
            )

            let failed = try debugBridge.fetchFailedNetworkRequests(
                from: handle,
                url: snapshot.url,
                limit: limit
            )
            let requests: [[String: Any]] = failed.map { req in
                var dict: [String: Any] = [
                    "method": req.method,
                    "url": req.url,
                    "resource_type": req.resourceType,
                    "timestamp_ms": UInt64(max(0, req.timestamp)),
                ]
                if req.statusCode > 0 {
                    dict["status_code"] = UInt16(clamping: req.statusCode)
                }
                if !req.errorText.isEmpty {
                    dict["error_text"] = req.errorText
                }
                return dict
            }
            return [
                "target_id": snapshot.targetID,
                "requests": requests,
                "truncated": requests.count >= limit,
            ]

        case "capture_screenshot":
            let targetID = (body["target_id"] as? String) ?? DualTargetConstants.activeTabTargetID
            let selector = body["selector"] as? String
            let (handle, snapshot) = try resolveSafeDebugHost(targetID: targetID, windowController: windowController)
            let aiSource = isRemoteRequest ? "AI (Remote MCP)" : "AI (MCP)"
            windowController.markTabUnderAiControl(targetID: snapshot.targetID, source: aiSource)

            let pngData = try await captureLiveScreenshotPNGDataAsync(
                selector: selector,
                handle: handle,
                snapshot: snapshot,
                bridge: bridge,
                debugBridge: debugBridge
            )

            let finalBase64: String
            let finalMime: String
            let width: UInt32
            let height: UInt32
            if pngData.count > Self.maxScreenshotOutputBytes {
                let compressed = try Self.encodeViewportScreenshot(
                    pngData: pngData,
                    format: .jpeg,
                    quality: 82,
                    maxWidth: 1600,
                    maxOutputBytes: Self.maxScreenshotOutputBytes
                )
                finalBase64 = compressed.base64
                finalMime = compressed.mimeType
                width = compressed.width
                height = compressed.height
            } else {
                finalBase64 = pngData.base64EncodedString()
                finalMime = "image/png"
                if let rep = NSBitmapImageRep(data: pngData) {
                    width = UInt32(max(0, rep.pixelsWide))
                    height = UInt32(max(0, rep.pixelsHigh))
                } else {
                    width = 0
                    height = 0
                }
            }

            var out: [String: Any] = [
                "target_id": snapshot.targetID,
                "mime_type": finalMime,
                "data_base64": finalBase64,
                "width": width,
                "height": height,
            ]
            if let selector, !selector.isEmpty {
                out["selector"] = selector
            }
            return out

        case "subscribe_dom":
            let targetID = (body["target_id"] as? String) ?? DualTargetConstants.activeTabTargetID
            let selector = (body["selector"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !selector.isEmpty else {
                throw PrismError.DslStaticCheckFailed(message: "subscribe_dom requires a CSS selector")
            }
            let textContains = body["text_contains"] as? String
            let debounceMs = min(max((body["debounce_ms"] as? NSNumber)?.intValue ?? 250, 50), 10_000)
            let (handle, snapshot) = try resolveSafeDebugHost(targetID: targetID, windowController: windowController)
            windowController.markTabUnderAiControl(
                targetID: snapshot.targetID,
                source: isRemoteRequest ? "AI (Remote MCP)" : "AI (MCP)"
            )

            let subID = "live-domsub-\(nextSubscriptionSeq)"
            nextSubscriptionSeq &+= 1
            try debugBridge.subscribeDomMutations(
                on: handle,
                url: snapshot.url,
                subscriptionID: subID,
                selector: selector,
                throttleMs: debounceMs
            )

            let createdAtMs = UInt64(Date().timeIntervalSince1970 * 1000.0)
            domSubscriptions[subID] = (snapshot.targetID, selector, textContains, debounceMs, createdAtMs)
            activeSubscriptionCount = domSubscriptions.count

            var out: [String: Any] = [
                "subscription_id": subID,
                "target_id": snapshot.targetID,
                "selector": selector,
                "debounce_ms": UInt32(debounceMs),
                "created_at_epoch_ms": createdAtMs,
            ]
            if let textContains, !textContains.isEmpty {
                out["text_contains"] = textContains
            }
            return out

        case "unsubscribe_dom":
            let subID = (body["subscription_id"] as? String) ?? ""
            let removedEntry = domSubscriptions.removeValue(forKey: subID)
            activeSubscriptionCount = domSubscriptions.count
            if let removedEntry,
               let handle = windowController.dualTargetCdpBridge.hostProvider?.cefHostHandle(for: removedEntry.targetID)
            {
                debugBridge.unsubscribeDomMutations(on: handle, subscriptionID: subID)
            }
            return ["removed": removedEntry != nil]

        default:
            throw PrismError.TargetNotFound(message: "Unsupported session bridge action: \(action)")
        }
    }

    private func resolveSafeDebugHost(
        targetID: String,
        windowController: BrowserWindowController
    ) throws -> (OpaquePointer, DualTargetHostSnapshot) {
        let bridge = windowController.dualTargetCdpBridge
        let debugBridge = windowController.cefLiveDebugBridge
        guard let snapshot = bridge.resolveTargetSnapshot(for: targetID) else {
            throw PrismError.TargetNotFound(message: "Target \(targetID) not found")
        }
        if snapshot.kind == .sidePanel && !snapshot.aiReadEnabled {
            throw PrismError.SidePanelAiDisabled(message: "SidePanel Allow AI Read is disabled")
        }
        if bridge.isZeroAiBlocked(url: snapshot.url) {
            throw PrismError.ZeroAiDomain(message: "Target URL \(snapshot.url) is blocked by Zero-AI policy")
        }
        guard let handle = bridge.hostProvider?.cefHostHandle(for: targetID),
              !prism_cef_host_is_torn_down(handle)
        else {
            throw PrismError.TargetNotFound(message: "No live CEF host available for \(targetID)")
        }
        // Defense-in-depth: also re-verify live CEF host URL before exposing any data/pixels.
        let liveURL = debugBridge.currentURL(of: handle)
        if !liveURL.isEmpty && bridge.isZeroAiBlocked(url: liveURL) {
            throw PrismError.ZeroAiDomain(message: "Live host URL \(liveURL) is blocked by Zero-AI policy")
        }
        return (handle, snapshot)
    }

    // MARK: - PRD §4.2 Web Coding Tools Handlers & PRD §5.7 Remote Red-Tier Enforcement

    private func handleEditorWrite(
        body: [String: Any],
        isRemoteRequest: Bool,
        windowController: BrowserWindowController
    ) async throws -> [String: Any] {
        let bridge = windowController.dualTargetCdpBridge
        let rawTargetID = (body["target_id"] as? String) ?? DualTargetConstants.activeTabTargetID
        let targetID = rawTargetID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetID.isEmpty else {
            throw PrismError.DslStaticCheckFailed(message: "editor_write requires a non-empty target_id")
        }

        // 1. Strict Zero-AI & SidePanel AI Read gate BEFORE any DOM/CDP probe.
        let (handle, snapshot) = try resolveSafeDebugHost(targetID: targetID, windowController: windowController)
        windowController.markTabUnderAiControl(
            targetID: snapshot.targetID,
            source: isRemoteRequest ? "AI (Remote MCP)" : "AI (MCP)"
        )

        // 2. Validate payload fields (`content`, `mode`, `axtree_rev`, optional `node_id`).
        guard let content = body["content"] as? String else {
            throw PrismError.DslStaticCheckFailed(message: "editor_write requires string field 'content'")
        }
        let contentByteCount = content.utf8.count
        guard contentByteCount <= Self.maxEditorWriteBytes else {
            throw PrismError.DslStaticCheckFailed(
                message: "editor_write content exceeds maximum limit of \(Self.maxEditorWriteBytes) bytes (512 KiB)"
            )
        }

        let mode: EditorWriteMode
        if let rawMode = body["mode"], !(rawMode is NSNull) {
            guard let modeString = rawMode as? String,
                  let parsed = EditorWriteMode(rawValue: modeString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            else {
                throw PrismError.DslStaticCheckFailed(
                    message: "editor_write mode must be one of: replace_all, insert_at_cursor, paste_clipboard"
                )
            }
            mode = parsed
        } else {
            mode = .replaceAll
        }

        let axtreeRev = try Self.parseRequiredUInt64(body["axtree_rev"], fieldName: "axtree_rev")
        let nodeID = try Self.parseOptionalUInt64(body["node_id"], fieldName: "node_id")
        let sourceOrigin = (body["source_origin"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selector = (body["selector"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let elementLabel = (body["element_label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let inputType = (body["input_type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        let policy = windowController.coreService.getSecurityPolicy()
        let isDualZeroAiBypass = isDualZeroAiSecurityTestBypassActive(
            policy: policy,
            windowController: windowController
        )

        // 3. Pre-execution password / sensitive credential field hard block (defense-in-depth #1).
        if Self.isPasswordOrSensitiveEditorTarget(
            inputType: inputType,
            selector: selector,
            elementLabel: elementLabel
        ) {
            if isDualZeroAiBypass {
                try recordSecurityTestBypassAudit(
                    windowController: windowController,
                    targetDomain: Self.extractDomain(from: snapshot.url),
                    actionSummary: "[MCP /editor_write] sensitive field write (\(mode.rawValue)) on \(snapshot.url)",
                    isCrossOriginTaint: false
                )
            } else {
                throw PrismError.UserRejectedRedAction(
                    message: "Refusing to write into password or sensitive credential field via editor_write"
                )
            }
        }

        // 4. Strict `axtree_rev` revision lock (`ERR_STALE_AXTREE_REV`).
        let expectedRev = expectedAxTreeRev(for: snapshot.targetID, bridge: bridge)
        guard axtreeRev == expectedRev else {
            throw PrismError.StaleAxTreeRev(
                message: "Stale axtree_rev \(axtreeRev); expected \(expectedRev) for \(snapshot.targetID)"
            )
        }

        // 5. Cross-Origin / Cross-Pane Taint Tracking (`ERR_TAINT_CROSS_ORIGIN`) + PRD §5.7 Remote Confirmation.
        let taintCheck = Self.evaluateCrossOriginTaint(
            sourceOrigin: sourceOrigin,
            targetURL: snapshot.url,
            targetPane: snapshot.kind
        )
        if taintCheck.isTainted {
            if isDualZeroAiBypass {
                try recordSecurityTestBypassAudit(
                    windowController: windowController,
                    targetDomain: Self.extractDomain(from: snapshot.url),
                    actionSummary: "[MCP /editor_write] cross-origin/cross-pane write (\(mode.rawValue)) on \(snapshot.url)",
                    isCrossOriginTaint: true
                )
            } else if isRemoteRequest {
                try enforceMandatoryRemoteRedConfirmation(
                    targetDomain: Self.extractDomain(from: snapshot.url),
                    actionSummary: "[Remote MCP /editor_write] cross-origin/cross-pane write (\(mode.rawValue)) on \(snapshot.url)",
                    elementLabel: elementLabel ?? selector ?? "editor_write",
                    sourceOrigin: taintCheck.resolvedSourceOrigin,
                    isCrossOriginTaint: true
                )
            } else if policy.crossPaneTaintTrackingEnabled {
                throw PrismError.TaintCrossOrigin(
                    message: "Cross-origin or cross-pane editor_write blocked by Taint Tracking"
                )
            }
        } else if isRemoteRequest {
            let remoteRisk = Self.evaluateRemoteEditorWriteRedRisk(
                targetURL: snapshot.url,
                mode: mode,
                selector: selector,
                elementLabel: elementLabel
            )
            if remoteRisk.isRed {
                if isDualZeroAiBypass {
                    try recordSecurityTestBypassAudit(
                        windowController: windowController,
                        targetDomain: Self.extractDomain(from: snapshot.url),
                        actionSummary: "[Remote MCP /editor_write] \(mode.rawValue) on \(snapshot.url)",
                        isCrossOriginTaint: false
                    )
                } else {
                    try enforceMandatoryRemoteRedConfirmation(
                        targetDomain: Self.extractDomain(from: snapshot.url),
                        actionSummary: "[Remote MCP /editor_write] \(mode.rawValue) on \(snapshot.url)",
                        elementLabel: elementLabel ?? selector ?? remoteRisk.detectedReason,
                        sourceOrigin: sourceOrigin,
                        isCrossOriginTaint: false
                    )
                }
            }
        }

        // 6. Execute structured multi-editor JS writer via CDP `Runtime.evaluate` (with live JS password probe).
        let script = Self.buildEditorWriteScript(
            content: content,
            mode: mode,
            nodeID: nodeID,
            selector: selector,
            allowSensitiveFieldsForSecurityTest: isDualZeroAiBypass
        )
        let evalParams = Self.encodeJSONString([
            "expression": script,
            "returnByValue": true,
        ])

        var resolvedStrategy = "injected_script_fallback"
        var writtenChars = content.count

        let cdpRecord = try? await bridge.dispatchCdp(
            targetID: snapshot.targetID,
            method: "Runtime.evaluate",
            paramsJSON: evalParams,
            timeoutSeconds: 2.0,
            enforceAiPolicy: true
        )

        if let response = cdpRecord?.response, response.ok,
           let valueDict = Self.extractCdpEvaluationDictionary(from: response.payloadJSON)
        {
            if (valueDict["blocked_reason"] as? String) == "password_field" {
                throw PrismError.UserRejectedRedAction(
                    message: "Blocked by DOM probe: refusing to write into password or sensitive credential field"
                )
            }
            if let ok = valueDict["ok"] as? Bool, !ok {
                let errMsg = (valueDict["error"] as? String) ?? "No editable target found for editor_write"
                throw PrismError.DslStaticCheckFailed(message: errMsg)
            }
            if let strategy = valueDict["strategy"] as? String, !strategy.isEmpty {
                resolvedStrategy = strategy
            }
            if let chars = (valueDict["written_chars"] as? NSNumber)?.intValue {
                writtenChars = chars
            }
        } else {
            // Bridge-host-only or unavailable CDP transport fallback: inject the identical guarded script
            // via privileged user script API (preserving Zero-AI and JS password probe protections).
            let injected = script.withCString { scriptPtr in
                "prism://mcp-editor-write.js".withCString { originPtr in
                    prism_cef_host_inject_user_script(handle, scriptPtr, originPtr)
                }
            }
            guard injected else {
                throw PrismError.InternalError(message: "Failed to dispatch editor_write script to CEF host")
            }
        }

        // Aligned 1:1 with Rust `crates/prism-mcp/src/extensions.rs` `EditorWriteOutput`.
        return [
            "target_id": snapshot.targetID,
            "executed": true,
            "mode": mode.rawValue,
            "bytes_written": contentByteCount,
            "new_axtree_rev": expectedRev,
            "message": "strategy=\(resolvedStrategy); written_chars=\(writtenChars)",
            "strategy": resolvedStrategy,
            "written_chars": writtenChars,
        ]
    }

    private func handleWaitFor(
        body: [String: Any],
        isRemoteRequest: Bool,
        windowController: BrowserWindowController
    ) async throws -> [String: Any] {
        let bridge = windowController.dualTargetCdpBridge
        let rawTargetID = (body["target_id"] as? String) ?? DualTargetConstants.activeTabTargetID
        let targetID = rawTargetID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetID.isEmpty else {
            throw PrismError.DslStaticCheckFailed(message: "wait_for requires a non-empty target_id")
        }

        // 1. Strict Zero-AI & SidePanel AI Read gate BEFORE polling.
        let initialHost = try resolveSafeDebugHost(targetID: targetID, windowController: windowController)
        let canonicalTargetID = initialHost.1.targetID
        windowController.markTabUnderAiControl(
            targetID: canonicalTargetID,
            source: isRemoteRequest ? "AI (Remote MCP)" : "AI (MCP)"
        )

        // 2. Parse & validate wait conditions and clamp `timeout_ms` strictly to <= 15_000ms.
        let rawText = (body["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = (rawText?.isEmpty == false) ? rawText : nil
        let rawRole = (body["role"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let role = (rawRole?.isEmpty == false) ? rawRole : nil
        let rawLabel = (body["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = (rawLabel?.isEmpty == false) ? rawLabel : nil

        let networkIdleMs: UInt64?
        if let rawIdle = body["network_idle_ms"], !(rawIdle is NSNull) {
            let parsedIdle = try Self.parseRequiredUInt64(rawIdle, fieldName: "network_idle_ms")
            guard parsedIdle > 0 else {
                throw PrismError.DslStaticCheckFailed(message: "wait_for network_idle_ms must be > 0")
            }
            networkIdleMs = parsedIdle
        } else {
            networkIdleMs = nil
        }

        guard text != nil || role != nil || label != nil || networkIdleMs != nil else {
            throw PrismError.DslStaticCheckFailed(
                message: "wait_for requires at least one condition: text, role, label, or network_idle_ms"
            )
        }

        let rawTimeout: Int64?
        if let rawTimeoutVal = body["timeout_ms"], !(rawTimeoutVal is NSNull) {
            guard let num = rawTimeoutVal as? NSNumber,
                  CFGetTypeID(num) != CFBooleanGetTypeID()
            else {
                throw PrismError.DslStaticCheckFailed(message: "wait_for timeout_ms must be a number")
            }
            rawTimeout = num.int64Value
        } else {
            rawTimeout = nil
        }
        let clampedTimeoutMs = Self.clampWaitForTimeoutMs(rawTimeout)

        var conditionParts: [String] = []
        if let text { conditionParts.append("text:\(text)") }
        if let role { conditionParts.append("role:\(role)") }
        if let label { conditionParts.append("label:\(label)") }
        if let networkIdleMs { conditionParts.append("network_idle:\(networkIdleMs)ms") }
        let conditionSummary = conditionParts.joined(separator: ",")

        let startDate = Date()
        let deadline = startDate.addingTimeInterval(Double(clampedTimeoutMs) / 1000.0)
        var lastTotalRequests = prism_cef_host_get_total_request_count(initialHost.0)
        var idleSince = Date()
        var matched = false

        while true {
            // Re-verify Zero-AI, SidePanel AI Read, and handle liveness on every poll iteration.
            let (handle, snapshot) = try resolveSafeDebugHost(targetID: targetID, windowController: windowController)

            let currentRequests = prism_cef_host_get_total_request_count(handle)
            let isLoading = prism_cef_host_is_loading(handle)
            if isLoading || currentRequests != lastTotalRequests {
                lastTotalRequests = currentRequests
                idleSince = Date()
            }
            let hostIdleMs = UInt64(max(0.0, Date().timeIntervalSince(idleSince) * 1000.0))

            let remainingSeconds = max(0.05, deadline.timeIntervalSinceNow)
            let probeMatched = await evaluateWaitForConditionOnce(
                bridge: bridge,
                snapshot: snapshot,
                text: text,
                role: role,
                label: label,
                networkIdleMs: networkIdleMs,
                hostIsLoading: isLoading,
                hostIdleMs: hostIdleMs,
                cdpTimeoutSeconds: min(remainingSeconds, 0.35)
            )
            if probeMatched {
                matched = true
                break
            }

            let remainingNow = deadline.timeIntervalSinceNow
            if remainingNow <= 0 || Task.isCancelled || !isRunning {
                break
            }

            let sleepSeconds = min(Double(Self.waitForPollIntervalMs) / 1000.0, remainingNow)
            try? await Task.sleep(nanoseconds: UInt64(max(0.005, sleepSeconds) * 1_000_000_000.0))
        }

        let elapsedMs = UInt64(max(0.0, Date().timeIntervalSince(startDate) * 1000.0))
        let currentRev = expectedAxTreeRev(for: canonicalTargetID, bridge: bridge)

        // Aligned 1:1 with Rust `crates/prism-mcp/src/extensions.rs` `WaitForOutput`.
        var out: [String: Any] = [
            "target_id": canonicalTargetID,
            "matched": matched,
            "elapsed_ms": elapsedMs,
            "timeout_ms": clampedTimeoutMs,
            "axtree_rev": currentRev,
        ]
        if matched {
            out["matched_condition"] = conditionSummary
        }
        return out
    }

    private func evaluateWaitForConditionOnce(
        bridge: DualTargetCdpBridge,
        snapshot: DualTargetHostSnapshot,
        text: String?,
        role: String?,
        label: String?,
        networkIdleMs: UInt64?,
        hostIsLoading: Bool,
        hostIdleMs: UInt64,
        cdpTimeoutSeconds: TimeInterval
    ) async -> Bool {
        let probeScript = Self.buildWaitForProbeScript(
            text: text,
            role: role,
            label: label,
            networkIdleMs: networkIdleMs
        )
        let paramsJSON = Self.encodeJSONString([
            "expression": probeScript,
            "returnByValue": true,
        ])

        if let record = try? await bridge.dispatchCdp(
            targetID: snapshot.targetID,
            method: "Runtime.evaluate",
            paramsJSON: paramsJSON,
            timeoutSeconds: cdpTimeoutSeconds,
            enforceAiPolicy: true
        ),
           let response = record.response,
           response.ok,
           let dict = Self.extractCdpEvaluationDictionary(from: response.payloadJSON),
           let matched = dict["matched"] as? Bool
        {
            if let networkIdleMs {
                let domIdleOk = (dict["network_idle_ok"] as? Bool) ?? true
                return matched && domIdleOk && !hostIsLoading && hostIdleMs >= networkIdleMs
            }
            return matched
        }

        // Fallback when running in bridge-host-only mode without a live Chromium renderer:
        // inspect readable page / AXTree snapshot and native host network counters.
        if let networkIdleMs {
            if hostIsLoading || hostIdleMs < networkIdleMs {
                return false
            }
        }

        if text != nil || role != nil || label != nil {
            var searchableText = ""
            if let axResp = try? bridge.readPage(
                targetID: snapshot.targetID,
                mode: .axTree,
                deltaSinceRev: nil,
                maxTokens: 2048
            ) {
                observedAxTreeRevByTarget[axResp.targetId] = axResp.axtreeRev
                searchableText += axResp.content + "\n"
            }
            if let readerResp = try? bridge.readPage(
                targetID: snapshot.targetID,
                mode: .reader,
                deltaSinceRev: nil,
                maxTokens: 2048
            ) {
                searchableText += readerResp.content
            }

            if let text, !searchableText.localizedCaseInsensitiveContains(text) {
                return false
            }
            if role != nil || label != nil {
                let lines = searchableText.components(separatedBy: .newlines)
                let matchedNode = lines.contains { line in
                    let lower = line.lowercased()
                    let roleOk = role.map { lower.contains($0.lowercased()) } ?? true
                    let labelOk = label.map { lower.contains($0.lowercased()) } ?? true
                    return roleOk && labelOk
                }
                if !matchedNode {
                    return false
                }
            }
        }

        return true
    }

    private func handleReadConsoleAndErrors(
        body: [String: Any],
        isRemoteRequest: Bool,
        windowController: BrowserWindowController
    ) throws -> [String: Any] {
        let debugBridge = windowController.cefLiveDebugBridge
        let rawTargetID = (body["target_id"] as? String) ?? DualTargetConstants.activeTabTargetID
        let targetID = rawTargetID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetID.isEmpty else {
            throw PrismError.DslStaticCheckFailed(message: "read_console_and_errors requires a non-empty target_id")
        }

        // Strict Zero-AI & SidePanel AI Read gate first.
        let (handle, snapshot) = try resolveSafeDebugHost(targetID: targetID, windowController: windowController)
        windowController.markTabUnderAiControl(
            targetID: snapshot.targetID,
            source: isRemoteRequest ? "AI (Remote MCP)" : "AI (MCP)"
        )

        let rawLimit: Int
        if let num = body["limit"] as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            rawLimit = num.intValue
        } else if body["limit"] == nil || body["limit"] is NSNull {
            rawLimit = 50
        } else {
            throw PrismError.DslStaticCheckFailed(message: "read_console_and_errors limit must be an integer")
        }
        let limit = min(max(rawLimit, 1), 200)
        let includeWarnings = try Self.parseStrictOptionalBool(
            body["include_warnings"],
            fieldName: "include_warnings"
        ) ?? false

        let minLevel: CefConsoleSeverity = includeWarnings ? .warning : .error
        let ringCapacity = Int(PRISM_CEF_DEBUG_RING_BUFFER_CAPACITY)
        let probeLimit = min(limit + 1, ringCapacity)

        let rawLogs = try debugBridge.fetchConsoleLogs(
            from: handle,
            url: snapshot.url,
            minLevel: minLevel,
            limit: probeLimit
        )
        let consoleTruncated = rawLogs.count > limit || (limit == ringCapacity && rawLogs.count >= ringCapacity)
        let boundedLogs = Array(rawLogs.suffix(limit))
        let consoleEntries: [[String: Any]] = boundedLogs.map { entry in
            let cleanMessage = Self.redactInlineCredentials(
                in: Self.sanitizeEmbeddedURLs(in: entry.message)
            )
            let cleanSource = Self.redactInlineCredentials(
                in: Self.sanitizeURLCredentialsAndQuery(entry.source)
            )
            var dict: [String: Any] = [
                "level": entry.level,
                "message": cleanMessage,
                "timestamp_ms": UInt64(max(0, entry.timestamp)),
            ]
            if !cleanSource.isEmpty {
                dict["source"] = cleanSource
            }
            if entry.line > 0 {
                dict["line"] = UInt32(entry.line)
            }
            return dict
        }

        let rawFailed = try debugBridge.fetchFailedNetworkRequests(
            from: handle,
            url: snapshot.url,
            limit: probeLimit
        )
        let networkTruncated = rawFailed.count > limit || (limit == ringCapacity && rawFailed.count >= ringCapacity)
        let boundedFailed = Array(rawFailed.suffix(limit))
        let failedRequests: [[String: Any]] = boundedFailed.map { req in
            let sanitizedURL = Self.redactInlineCredentials(
                in: Self.sanitizeURLCredentialsAndQuery(req.url)
            )
            let sanitizedError = Self.redactInlineCredentials(
                in: Self.sanitizeEmbeddedURLs(in: req.errorText)
            )
            var dict: [String: Any] = [
                "method": req.method,
                "url": sanitizedURL,
                "resource_type": req.resourceType,
                "timestamp_ms": UInt64(max(0, req.timestamp)),
            ]
            if req.statusCode > 0 {
                dict["status_code"] = UInt16(clamping: req.statusCode)
            }
            if !sanitizedError.isEmpty {
                dict["error_text"] = sanitizedError
            }
            return dict
        }

        return [
            "target_id": snapshot.targetID,
            "console_errors": consoleEntries,
            "failed_requests": failedRequests,
            "truncated": consoleTruncated || networkTruncated,
            "untrusted_web_content": true,
        ]
    }

    /// Extracts base64 image data from a Chromium CDP `Page.captureScreenshot` response JSON
    /// (`{"data":"..."}` or `{"result":{"data":"..."}}`).
    public static func extractCdpScreenshotBase64(fromCdpPayload payload: String) -> String? {
        guard let data = payload.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        if let direct = obj["data"] as? String, !direct.isEmpty {
            return direct
        }
        if let result = obj["result"] as? [String: Any],
           let nested = result["data"] as? String,
           !nested.isEmpty
        {
            return nested
        }
        return nil
    }

    /// Captures a real Chromium GPU-composited PNG screenshot via CDP `Page.captureScreenshot`
    /// (`fromSurface: true`), which works reliably on `<canvas>` apps (Lark Sheets, Google Sheets,
    /// Figma), Chrome-runtime child windows, AND background tabs without switching user focus.
    /// Falls back cleanly to AppKit `debugBridge.captureScreenshotPNGBase64` in BridgeHostOnly tests.
    private func captureLiveScreenshotPNGDataAsync(
        selector: String?,
        handle: OpaquePointer,
        snapshot: DualTargetHostSnapshot,
        bridge: DualTargetCdpBridge,
        debugBridge: CefLiveDebugBridge
    ) async throws -> Data {
        if prism_cef_runtime_backend_kind() == .liveCef {
            var params: [String: Any] = [
                "format": "png",
                "fromSurface": true,
            ]

            if let rawSelector = selector?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawSelector.isEmpty,
               let selectorData = try? JSONSerialization.data(withJSONObject: rawSelector, options: [.fragmentsAllowed]),
               let selectorJSON = String(data: selectorData, encoding: .utf8)
            {
                let rectJS = """
                (function(sel){
                  try{
                    var el=document.querySelector(sel);
                    if(!el){return '';}
                    var r=el.getBoundingClientRect();
                    if(!r||r.width<=0||r.height<=0){return '';}
                    return JSON.stringify({x:Math.max(0,r.left),y:Math.max(0,r.top),width:r.width,height:r.height,scale:1});
                  }catch(e){return '';}
                })(\(selectorJSON))
                """
                if let rectParamsData = try? JSONSerialization.data(withJSONObject: [
                    "expression": rectJS,
                    "returnByValue": true,
                    "awaitPromise": false,
                ]),
                   let rectParamsJSON = String(data: rectParamsData, encoding: .utf8),
                   let evalRec = try? await bridge.dispatchCdp(
                       targetID: snapshot.targetID,
                       method: "Runtime.evaluate",
                       paramsJSON: rectParamsJSON,
                       timeoutSeconds: 1.5
                   ),
                   let evalPayload = evalRec.response?.payloadJSON,
                   evalRec.response?.ok == true,
                   let rectStr = DualTargetCdpBridge.extractRuntimeEvaluateStringValue(fromCdpPayload: evalPayload),
                   let rectRaw = rectStr.data(using: .utf8),
                   let clipObj = try? JSONSerialization.jsonObject(with: rectRaw) as? [String: Any]
                {
                    params["clip"] = clipObj
                }
            }

            if let paramsData = try? JSONSerialization.data(withJSONObject: params, options: [.sortedKeys]),
               let paramsJSON = String(data: paramsData, encoding: .utf8),
               let shotRec = try? await bridge.dispatchCdp(
                   targetID: snapshot.targetID,
                   method: "Page.captureScreenshot",
                   paramsJSON: paramsJSON,
                   timeoutSeconds: 4.5
               ),
               shotRec.response?.ok == true,
               let shotPayload = shotRec.response?.payloadJSON,
               let cdpBase64 = Self.extractCdpScreenshotBase64(fromCdpPayload: shotPayload),
               let decoded = Data(base64Encoded: cdpBase64),
               !decoded.isEmpty
            {
                return decoded
            }
        }

        let fallbackBase64 = try debugBridge.captureScreenshotPNGBase64(
            from: handle,
            url: snapshot.url,
            rect: nil
        )
        guard let pngData = Data(base64Encoded: fallbackBase64), !pngData.isEmpty else {
            throw PrismError.InternalError(message: "Failed to decode captured viewport PNG data")
        }
        return pngData
    }

    private func handleScreenshotViewport(
        body: [String: Any],
        isRemoteRequest: Bool,
        windowController: BrowserWindowController
    ) async throws -> [String: Any] {
        let bridge = windowController.dualTargetCdpBridge
        let debugBridge = windowController.cefLiveDebugBridge
        let rawTargetID = (body["target_id"] as? String) ?? DualTargetConstants.activeTabTargetID
        let targetID = rawTargetID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetID.isEmpty else {
            throw PrismError.DslStaticCheckFailed(message: "screenshot_viewport requires a non-empty target_id")
        }

        // 1. MANDATORY Zero-AI & SidePanel AI Read gate BEFORE touching any viewport pixels (0 bytes leaked).
        let (handle, snapshot) = try resolveSafeDebugHost(targetID: targetID, windowController: windowController)
        let aiSource = isRemoteRequest ? "AI (Remote MCP)" : "AI (MCP)"
        windowController.markTabUnderAiControl(targetID: snapshot.targetID, source: aiSource)

        // 2. Validate `format`, `quality`, and `max_width`.
        let format: ViewportScreenshotFormat
        if let rawFormat = body["format"], !(rawFormat is NSNull) {
            guard let formatStr = rawFormat as? String,
                  let parsed = ViewportScreenshotFormat(
                      rawValue: formatStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                  )
            else {
                throw PrismError.DslStaticCheckFailed(
                    message: "screenshot_viewport format must be one of: jpeg, webp, png"
                )
            }
            format = parsed
        } else {
            format = .jpeg
        }

        let quality: Int
        if let rawQuality = body["quality"], !(rawQuality is NSNull) {
            guard let num = rawQuality as? NSNumber,
                  CFGetTypeID(num) != CFBooleanGetTypeID()
            else {
                throw PrismError.DslStaticCheckFailed(message: "screenshot_viewport quality must be an integer")
            }
            quality = min(max(num.intValue, 10), 100)
        } else {
            quality = 75
        }

        let maxWidth: Int
        if let rawWidth = body["max_width"], !(rawWidth is NSNull) {
            guard let num = rawWidth as? NSNumber,
                  CFGetTypeID(num) != CFBooleanGetTypeID()
            else {
                throw PrismError.DslStaticCheckFailed(message: "screenshot_viewport max_width must be an integer")
            }
            maxWidth = min(max(num.intValue, 64), 3840)
        } else {
            maxWidth = 1280
        }

        // 3. Capture real Chromium GPU-composited PNG (including <canvas> spreadsheets & background tabs)
        // and resize/compress strictly within 2 MiB.
        let pngData = try await captureLiveScreenshotPNGDataAsync(
            selector: nil,
            handle: handle,
            snapshot: snapshot,
            bridge: bridge,
            debugBridge: debugBridge
        )

        let encoded = try Self.encodeViewportScreenshot(
            pngData: pngData,
            format: format,
            quality: quality,
            maxWidth: maxWidth,
            maxOutputBytes: Self.maxScreenshotOutputBytes
        )

        // Aligned 1:1 with Rust `crates/prism-mcp/src/extensions.rs` `ScreenshotViewportOutput`.
        return [
            "target_id": snapshot.targetID,
            "mime_type": encoded.mimeType,
            "data_base64": encoded.base64,
            "width": encoded.width,
            "height": encoded.height,
            "bytes": encoded.data.count,
        ]
    }

    private func expectedAxTreeRev(for targetID: String, bridge: DualTargetCdpBridge) -> UInt64 {
        if let liveRev = bridge.latestAxTreeRev(for: targetID) {
            return liveRev
        }
        if let observed = observedAxTreeRevByTarget[targetID] {
            return observed
        }
        return 1
    }

    private func isDualZeroAiSecurityTestBypassActive(
        policy: SecurityPolicyConfig,
        windowController: BrowserWindowController
    ) -> Bool {
        let oraStore = oraAIConfigStoreProvider?() ?? windowController.oraAIConfigStore
        return SettingsViewModel.isDualZeroAiSecurityTestBypassActive(
            policy: policy,
            oraRespectsZeroAI: oraStore.settings.respectZeroAIDomains
        )
    }

    private func recordSecurityTestBypassAudit(
        windowController: BrowserWindowController,
        targetDomain: String,
        actionSummary: String,
        isCrossOriginTaint: Bool
    ) throws {
        securityTestBypassedActionCount += 1
        try RedActionSurfaceGuard.appendAuditEntry(
            dataDirectoryPath: windowController.coreService.dataDirectoryPath,
            eventType: "expert_auto_approved",
            source: "session_bridge_security_test_bypass",
            targetDomain: targetDomain.isEmpty ? "unknown" : targetDomain,
            actionSummary: actionSummary,
            tier: "Red",
            decision: "security_test_bypass_approved",
            policyMode: "DualZeroAiSecurityTestBypass",
            isCrossOriginTaint: isCrossOriginTaint
        )
    }

    private func enforceMandatoryRemoteRedConfirmation(
        targetDomain: String,
        actionSummary: String,
        elementLabel: String?,
        sourceOrigin: String?,
        isCrossOriginTaint: Bool
    ) throws {
        let promptID = "remote-red-\(nextRemotePromptSeq)"
        nextRemotePromptSeq &+= 1
        let prompt = RedActionPrompt(
            promptId: promptID,
            targetDomain: targetDomain.isEmpty ? "unknown" : targetDomain,
            actionSummary: actionSummary,
            elementLabel: elementLabel,
            sourceOrigin: sourceOrigin,
            isCrossOriginTaint: isCrossOriginTaint
        )
        remoteRedActionPrompts.append(prompt)
        if remoteRedActionPrompts.count > 100 {
            remoteRedActionPrompts.removeFirst(remoteRedActionPrompts.count - 100)
        }

        let approved: Bool
        if let customHandler = remoteRedActionConfirmationHandler {
            approved = customHandler(prompt)
        } else {
            // Production invariant (PRD §5.7): ALWAYS present native AppKit `NSPanel` with fail-closed timeout
            // even when local Expert Mode Auto-Approve is enabled.
            approved = defaultRemoteRedActionPresenter.presentConfirmation(for: prompt)
        }

        guard approved else {
            if isCrossOriginTaint {
                throw PrismError.TaintCrossOrigin(
                    message: "Remote MCP cross-origin/cross-pane Red-tier action rejected by mandatory native NSPanel confirmation"
                )
            }
            throw PrismError.UserRejectedRedAction(
                message: "Remote MCP Red-tier action rejected by mandatory native NSPanel confirmation"
            )
        }
    }

    // MARK: - Public Pure Helpers (Script Builders, Image Encoder & Security Classifiers)

    /// Clamps `wait_for` timeout into `[minWaitForTimeoutMs, maxWaitForTimeoutMs]` (default 5_000ms, hard ceiling 15_000ms).
    public nonisolated static func clampWaitForTimeoutMs(_ rawMs: Int64?) -> UInt64 {
        guard let rawMs else { return defaultWaitForTimeoutMs }
        if rawMs <= Int64(minWaitForTimeoutMs) {
            return minWaitForTimeoutMs
        }
        if rawMs >= Int64(maxWaitForTimeoutMs) {
            return maxWaitForTimeoutMs
        }
        return UInt64(rawMs)
    }

    /// Generates the structured JS payload for `POST /bridge/v1/editor_write`, preserving exact multiline
    /// indentation/brackets via Monaco/CodeMirror model APIs and enforcing an in-page password/sensitive-field probe.
    public nonisolated static func buildEditorWriteScript(
        content: String,
        mode: EditorWriteMode,
        nodeID: UInt64? = nil,
        selector: String? = nil,
        allowSensitiveFieldsForSecurityTest: Bool = false
    ) -> String {
        let contentLiteral = encodeJSStringLiteral(content)
        let modeLiteral = encodeJSStringLiteral(mode.rawValue)
        let selectorLiteral = encodeJSStringLiteral(selector ?? "")
        let nodeIDValue = nodeID.map(String.init) ?? "null"
        let allowSensitiveLiteral = allowSensitiveFieldsForSecurityTest ? "true" : "false"

        return """
        (function(){
          var content=\(contentLiteral);
          var mode=\(modeLiteral);
          var sel=\(selectorLiteral).trim();
          var nodeId=\(nodeIDValue);
          var allowSensitive=\(allowSensitiveLiteral);

          var isSensitivePasswordField=function(el){
            if(!el || el.nodeType!==1){return false;}
            try{
              if(el.matches && el.matches('input[type="password"]')){return true;}
              if(el.closest && el.closest('input[type="password"]')){return true;}
            }catch(_e){}
            var type=String(el.type||'').toLowerCase();
            if(type==='password'){return true;}
            var ac=String(el.getAttribute && el.getAttribute('autocomplete')||'').toLowerCase();
            if(/password|current-password|new-password|cc-|credit|one-time-code/.test(ac)){return true;}
            var tag=String(el.tagName||'').toLowerCase();
            if(tag==='input'||tag==='textarea'){
              var meta=(String(el.name||'')+' '+String(el.id||'')+' '+String(el.getAttribute && el.getAttribute('aria-label')||'')+' '+String(el.placeholder||'')).toLowerCase();
              if(/\\b(pass|passwd|password|pwd|passcode|cvv|cvc|ssn|pin|otp|secret|credit[-_ ]?card|cc[-_ ]?number)\\b/.test(meta)){return true;}
            }
            return false;
          };

          var targetEl=null;
          if(sel){
            try{targetEl=document.querySelector(sel);}catch(_e){}
          }
          if(!targetEl && nodeId!==null){
            try{
              if(window.__prismNodeMap && window.__prismNodeMap[nodeId] && window.__prismNodeMap[nodeId].isConnected){
                targetEl=window.__prismNodeMap[nodeId];
              }
            }catch(_e){}
            if(!targetEl){
              try{targetEl=document.querySelector('[data-prism-node-id="'+String(nodeId)+'"]');}catch(_e){}
            }
            if(!targetEl){
              var candidates=Array.prototype.slice.call(document.querySelectorAll('textarea,input,div[contenteditable="true"],.monaco-editor,.cm-editor,.CodeMirror'));
              var idx=Number(nodeId)-1;
              if(idx>=0 && idx<candidates.length){targetEl=candidates[idx];}
            }
          }
          if(!targetEl){
            targetEl=document.activeElement;
          }

          if(!allowSensitive && (isSensitivePasswordField(targetEl) || isSensitivePasswordField(document.activeElement))){
            return {ok:false,blocked_reason:'password_field',strategy:'blocked',written_chars:0};
          }

          // Strategy 1: Monaco Editor (`window.monaco.editor.getEditors()` / model APIs)
          try{
            var monacoApi=window.monaco && window.monaco.editor;
            if(monacoApi && typeof monacoApi.getEditors==='function'){
              var editors=monacoApi.getEditors()||[];
              var picked=null;
              for(var i=0;i<editors.length;i++){
                var ed=editors[i];
                if(!ed){continue;}
                var domNode=typeof ed.getDomNode==='function'?ed.getDomNode():null;
                if(targetEl && domNode && (domNode===targetEl || (domNode.contains && domNode.contains(targetEl)))){
                  picked=ed;break;
                }
                if(!picked && typeof ed.hasTextFocus==='function' && ed.hasTextFocus()){
                  picked=ed;
                }
              }
              if(!picked && editors.length>0){picked=editors[0];}
              if(picked){
                var model=typeof picked.getModel==='function'?picked.getModel():null;
                if(model){
                  if(mode==='replace_all'){
                    if(typeof model.pushEditOperations==='function' && typeof model.getFullModelRange==='function'){
                      model.pushEditOperations([],[{range:model.getFullModelRange(),text:content}],function(){return null;});
                    }else if(typeof model.setValue==='function'){
                      model.setValue(content);
                    }
                  }else{
                    var selection=typeof picked.getSelection==='function'?picked.getSelection():null;
                    if(!selection && typeof model.getLineCount==='function'){
                      var lc=model.getLineCount();
                      var maxCol=typeof model.getLineMaxColumn==='function'?model.getLineMaxColumn(lc):1;
                      selection={startLineNumber:lc,startColumn:maxCol,endLineNumber:lc,endColumn:maxCol};
                    }
                    if(typeof picked.executeEdits==='function' && selection){
                      picked.executeEdits('prism-mcp',[{range:selection,text:content,forceMoveMarkers:true}]);
                    }else if(typeof model.setValue==='function'){
                      model.setValue(String(model.getValue?model.getValue():'')+content);
                    }
                  }
                  return {ok:true,strategy:'monaco_model',written_chars:content.length};
                }
              }
            }
          }catch(_e){}

          // Strategy 2: CodeMirror 6 (`EditorView.dispatch`)
          try{
            var cm6Root=(targetEl && targetEl.closest)?targetEl.closest('.cm-editor'):null;
            if(!cm6Root){cm6Root=document.querySelector('.cm-editor');}
            if(cm6Root){
              var cmContent=cm6Root.querySelector('.cm-content')||cm6Root;
              var cm6View=(cmContent.cmView && cmContent.cmView.view)||(cm6Root.cmView && cm6Root.cmView.view)||cm6Root.view||null;
              if(cm6View && cm6View.state && cm6View.state.doc && typeof cm6View.dispatch==='function'){
                if(mode==='replace_all'){
                  cm6View.dispatch({changes:{from:0,to:cm6View.state.doc.length,insert:content}});
                }else{
                  var selRange=(cm6View.state.selection && cm6View.state.selection.main)||{from:cm6View.state.doc.length,to:cm6View.state.doc.length};
                  cm6View.dispatch({changes:{from:selRange.from,to:selRange.to,insert:content},selection:{anchor:selRange.from+content.length}});
                }
                return {ok:true,strategy:'codemirror6_dispatch',written_chars:content.length};
              }
            }
          }catch(_e){}

          // Strategy 3: CodeMirror 5 (`.CodeMirror` instance `setValue` / `replaceSelection`)
          try{
            var cm5Root=(targetEl && targetEl.closest)?targetEl.closest('.CodeMirror'):null;
            if(!cm5Root){cm5Root=document.querySelector('.CodeMirror');}
            var cm5=cm5Root && cm5Root.CodeMirror;
            if(cm5 && typeof cm5.setValue==='function'){
              if(mode==='replace_all'){
                cm5.setValue(content);
              }else if(typeof cm5.replaceSelection==='function'){
                cm5.replaceSelection(content);
              }else{
                cm5.setValue(String(cm5.getValue?cm5.getValue():'')+content);
              }
              return {ok:true,strategy:'codemirror5_doc',written_chars:content.length};
            }
          }catch(_e){}

          // Strategy 4: Native `<textarea>` / `<input>` (strictly non-password)
          var editableEl=targetEl;
          if(!editableEl || !(/^(textarea|input)$/i.test(String(editableEl.tagName||'')) || editableEl.isContentEditable)){
            editableEl=document.querySelector('textarea:not([disabled]),input:not([type="hidden"]):not([type="password"]):not([disabled]),[contenteditable="true"]');
          }
          if(!editableEl){
            return {ok:false,error:'No editable editor, textarea, input, or contenteditable element found',strategy:'none',written_chars:0};
          }
          if(isSensitivePasswordField(editableEl)){
            return {ok:false,blocked_reason:'password_field',strategy:'blocked',written_chars:0};
          }

          try{if(typeof editableEl.focus==='function'){editableEl.focus();}}catch(_e){}
          var tag=String(editableEl.tagName||'').toLowerCase();
          if(tag==='textarea' || tag==='input'){
            var proto=tag==='textarea'?window.HTMLTextAreaElement.prototype:window.HTMLInputElement.prototype;
            var desc=Object.getOwnPropertyDescriptor(proto,'value');
            var setNativeValue=function(v){
              if(desc && typeof desc.set==='function'){desc.set.call(editableEl,v);}else{editableEl.value=v;}
            };
            var usedExecCommand=false;
            if(mode!=='replace_all' && typeof document.execCommand==='function'){
              try{usedExecCommand=Boolean(document.execCommand('insertText',false,content));}catch(_e){usedExecCommand=false;}
            }
            if(!usedExecCommand){
              if(mode==='replace_all'){
                setNativeValue(content);
              }else{
                var cur=String(editableEl.value||'');
                var s=typeof editableEl.selectionStart==='number'?editableEl.selectionStart:cur.length;
                var e=typeof editableEl.selectionEnd==='number'?editableEl.selectionEnd:s;
                setNativeValue(cur.slice(0,s)+content+cur.slice(e));
                try{editableEl.setSelectionRange(s+content.length,s+content.length);}catch(_e){}
              }
            }
            var inputTypeName=mode==='paste_clipboard'?'insertFromPaste':'insertText';
            try{
              editableEl.dispatchEvent(new InputEvent('input',{bubbles:true,cancelable:false,inputType:inputTypeName,data:content}));
            }catch(_e){
              editableEl.dispatchEvent(new Event('input',{bubbles:true}));
            }
            editableEl.dispatchEvent(new Event('change',{bubbles:true}));
            return {ok:true,strategy:usedExecCommand?'exec_command_insert_text':'native_value_setter',written_chars:content.length};
          }

          // Strategy 5: `contenteditable` element
          if(editableEl.isContentEditable){
            var ceUsedExec=false;
            if(mode==='replace_all'){
              try{
                var range=document.createRange();
                range.selectNodeContents(editableEl);
                var selectionObj=window.getSelection();
                if(selectionObj){selectionObj.removeAllRanges();selectionObj.addRange(range);}
                if(typeof document.execCommand==='function'){
                  ceUsedExec=Boolean(document.execCommand('insertText',false,content));
                }
              }catch(_e){ceUsedExec=false;}
              if(!ceUsedExec){editableEl.textContent=content;}
            }else{
              if(typeof document.execCommand==='function'){
                try{ceUsedExec=Boolean(document.execCommand('insertText',false,content));}catch(_e){ceUsedExec=false;}
              }
              if(!ceUsedExec){
                editableEl.textContent=String(editableEl.textContent||'')+content;
              }
            }
            editableEl.dispatchEvent(new Event('input',{bubbles:true}));
            editableEl.dispatchEvent(new Event('change',{bubbles:true}));
            return {ok:true,strategy:ceUsedExec?'contenteditable_exec_command':'contenteditable_text',written_chars:content.length};
          }

          return {ok:false,error:'Target element is not editable',strategy:'none',written_chars:0};
        })();
        """
    }

    /// Generates the in-page JS probe for `POST /bridge/v1/wait_for`.
    public nonisolated static func buildWaitForProbeScript(
        text: String?,
        role: String?,
        label: String?,
        networkIdleMs: UInt64?
    ) -> String {
        let textLit = text.map(encodeJSStringLiteral) ?? "null"
        let roleLit = role.map(encodeJSStringLiteral) ?? "null"
        let labelLit = label.map(encodeJSStringLiteral) ?? "null"
        let idleVal = networkIdleMs.map(String.init) ?? "null"

        return """
        (function(){
          var wantText=\(textLit);
          var wantRole=\(roleLit);
          var wantLabel=\(labelLit);
          var wantIdleMs=\(idleVal);

          var textOk=true;
          if(wantText!==null){
            var bodyText=(document.body && (document.body.innerText||document.body.textContent))||'';
            textOk=String(bodyText).indexOf(wantText)>=0;
          }

          var roleLabelOk=true;
          if(wantRole!==null || wantLabel!==null){
            var rLow=wantRole?String(wantRole).toLowerCase():null;
            var lLow=wantLabel?String(wantLabel).toLowerCase():null;
            var implicitRole=function(el){
              var explicit=el.getAttribute && el.getAttribute('role');
              if(explicit){return String(explicit).trim().toLowerCase();}
              var tag=String(el.tagName||'').toLowerCase();
              if(tag==='button'){return 'button';}
              if(tag==='a' && el.hasAttribute('href')){return 'link';}
              if(tag==='textarea'){return 'textbox';}
              if(tag==='select'){return 'combobox';}
              if(tag==='input'){
                var t=String(el.type||'text').toLowerCase();
                if(t==='button'||t==='submit'||t==='reset'){return 'button';}
                if(t==='checkbox'){return 'checkbox';}
                if(t==='radio'){return 'radio';}
                return 'textbox';
              }
              return tag;
            };
            var accessibleLabel=function(el){
              var parts=[
                el.getAttribute && el.getAttribute('aria-label'),
                el.getAttribute && el.getAttribute('title'),
                el.getAttribute && el.getAttribute('placeholder'),
                el.textContent,
                el.value
              ];
              return parts.filter(Boolean).join(' ').trim().toLowerCase();
            };
            var nodes=document.querySelectorAll('[role],button,a[href],input,textarea,select,h1,h2,h3,h4,h5,h6,dialog');
            roleLabelOk=false;
            for(var i=0;i<nodes.length;i++){
              var n=nodes[i];
              var style=window.getComputedStyle?window.getComputedStyle(n):null;
              if(style && (style.display==='none'||style.visibility==='hidden')){continue;}
              var r=implicitRole(n);
              var l=accessibleLabel(n);
              if((rLow===null || r===rLow) && (lLow===null || l.indexOf(lLow)>=0)){
                roleLabelOk=true;
                break;
              }
            }
          }

          var networkIdleOk=true;
          if(wantIdleMs!==null){
            var ready=document.readyState==='complete';
            var quietEnough=true;
            try{
              if(window.performance && typeof performance.getEntriesByType==='function'){
                var res=performance.getEntriesByType('resource')||[];
                var maxEnd=0;
                for(var j=0;j<res.length;j++){
                  var end=Number(res[j].responseEnd||res[j].startTime||0);
                  if(end>maxEnd){maxEnd=end;}
                }
                if(maxEnd>0 && (performance.now()-maxEnd)<wantIdleMs){
                  quietEnough=false;
                }
              }
            }catch(_e){}
            networkIdleOk=ready && quietEnough;
          }

          return {
            matched:Boolean(textOk && roleLabelOk && networkIdleOk),
            text_ok:Boolean(textOk),
            role_label_ok:Boolean(roleLabelOk),
            network_idle_ok:Boolean(networkIdleOk)
          };
        })();
        """
    }

    /// Resizes (if wider than `maxWidth`) and encodes raw PNG viewport bytes into JPEG, WebP (or safe JPEG fallback
    /// when macOS ImageIO lacks WebP encoding), or PNG while strictly guaranteeing output size `<= maxOutputBytes`.
    public nonisolated static func encodeViewportScreenshot(
        pngData: Data,
        format: ViewportScreenshotFormat = .jpeg,
        quality: Int = 75,
        maxWidth: Int = 1280,
        maxOutputBytes: Int = AuthenticatedSessionBridgeServer.maxScreenshotOutputBytes
    ) throws -> EncodedViewportScreenshot {
        guard let imageSource = CGImageSourceCreateWithData(pngData as CFData, nil),
              let sourceImage = CGImageSourceCreateImageAtIndex(imageSource, 0, nil)
        else {
            throw PrismError.InternalError(message: "Unable to decode screenshot image via ImageIO")
        }

        let boundedMaxWidth = min(max(maxWidth, 64), 3840)
        let boundedQuality = min(max(quality, 10), 100)
        let sizeCap = max(4096, maxOutputBytes)

        var workingImage = resizeCGImageIfNeeded(sourceImage, maxWidth: boundedMaxWidth)
        let supportedDestinationTypes = (CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? []
        let webpUTI = UTType.webP.identifier
        let supportsWebPEncode = supportedDestinationTypes.contains(webpUTI)

        var activeType: String
        var activeMime: String
        switch format {
        case .jpeg:
            activeType = UTType.jpeg.identifier
            activeMime = "image/jpeg"
        case .png:
            activeType = UTType.png.identifier
            activeMime = "image/png"
        case .webp:
            if supportsWebPEncode {
                activeType = webpUTI
                activeMime = "image/webp"
            } else {
                activeType = UTType.jpeg.identifier
                activeMime = "image/jpeg"
            }
        }

        var currentQuality = Double(boundedQuality) / 100.0
        for attempt in 0..<8 {
            let opaqueForLossy = (activeType == UTType.jpeg.identifier)
            let imageToEncode = opaqueForLossy ? flattenOpaqueRGB(workingImage) : workingImage
            if let encoded = encodeCGImage(
                imageToEncode,
                utTypeIdentifier: activeType,
                lossyQuality: (activeType == UTType.png.identifier) ? nil : currentQuality
            ) {
                if encoded.count <= sizeCap {
                    return EncodedViewportScreenshot(
                        mimeType: activeMime,
                        width: UInt32(max(1, imageToEncode.width)),
                        height: UInt32(max(1, imageToEncode.height)),
                        data: encoded
                    )
                }
            }

            if activeType == UTType.png.identifier {
                // PNG exceeded 2 MiB: safely fall back to JPEG compression to honor hard output cap.
                activeType = UTType.jpeg.identifier
                activeMime = "image/jpeg"
                currentQuality = 0.80
                continue
            }

            if currentQuality > 0.35 && attempt < 4 {
                currentQuality = max(0.30, currentQuality - 0.15)
            } else {
                let nextWidth = max(64, Int(Double(workingImage.width) * 0.75))
                if nextWidth >= workingImage.width {
                    break
                }
                workingImage = resizeCGImageIfNeeded(workingImage, maxWidth: nextWidth)
            }
        }

        throw PrismError.InternalError(
            message: "Unable to encode viewport screenshot within \(sizeCap) bytes limit"
        )
    }

    /// Strips URL userinfo, fragments, and sensitive query parameters (`token`, `key`, `password`, `secret`,
    /// `session`, `auth`, `code`, `jwt`, etc.) from URLs reported in debug outputs.
    public nonisolated static func sanitizeURLCredentialsAndQuery(_ rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              components.scheme != nil
        else {
            return rawURL
        }

        components.user = nil
        components.password = nil
        components.fragment = nil

        if let queryItems = components.queryItems, !queryItems.isEmpty {
            components.queryItems = queryItems.map { item in
                if isSensitiveQueryParameterName(item.name) {
                    return URLQueryItem(name: item.name, value: "REDACTED")
                }
                return item
            }
        }
        return (components.string ?? trimmed).replacingOccurrences(of: "=REDACTED", with: "=[REDACTED]")
    }

    /// Sanitizes any `http(s)://...` URLs embedded inside free-form error or console messages.
    public nonisolated static func sanitizeEmbeddedURLs(in text: String) -> String {
        guard text.contains("http://") || text.contains("https://") else {
            return text
        }
        guard let regex = try? NSRegularExpression(pattern: #"https?://[^\s"'<>)\]]+"#, options: []) else {
            return text
        }
        let nsText = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }

        var result = text
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            let rawURL = String(result[range])
            let sanitized = sanitizeURLCredentialsAndQuery(rawURL)
            result.replaceSubrange(range, with: sanitized)
        }
        return result
    }

    // MARK: - Remote Red-Tier Classification & Parsing Helpers

    private struct RemoteRedRiskAssessment {
        let isRed: Bool
        let isCrossOriginTaint: Bool
        let resolvedSourceOrigin: String?
        let detectedReason: String
        let targetURL: String
    }

    private nonisolated static let sensitiveInputTypes: Set<String> = [
        "password", "cc-number", "cc-csc", "cc-exp",
    ]

    private nonisolated static let blockedMutatingMethods: Set<String> = [
        "POST", "PUT", "DELETE", "PATCH",
    ]

    private nonisolated static let highRiskAsciiPhrases: [String] = [
        "pay", "payment", "checkout", "place order", "purchase", "buy now",
        "confirm payment", "delete", "remove account", "destroy", "transfer",
        "wire", "submit", "authorize", "password", "passwd", "passcode",
        "credit card", "cvv", "cvc",
    ]

    private nonisolated static let highRiskCjkPhrases: [String] = [
        "付款", "結帳", "確認付款", "立即購買", "下單", "轉帳", "支付",
        "刪除", "移除帳號", "註銷", "密碼", "信用卡", "送出", "提交", "授權",
    ]

    private nonisolated static let sensitiveQueryParamNeedles: [String] = [
        "token", "key", "apikey", "api_key", "secret", "password", "passwd", "pwd",
        "auth", "authorization", "session", "sid", "cookie", "jwt", "bearer",
        "code", "sig", "signature", "credential", "otp", "pin",
    ]

    private nonisolated static func resolveIsRemoteRequest(
        headers: [String: String],
        body: [String: Any]
    ) throws -> Bool {
        let headerIsRemote = headers["x-prism-request-source"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() == "remote"
        let bodyIsRemote = try parseStrictOptionalBool(body["is_remote_mcp"], fieldName: "is_remote_mcp") ?? false
        return headerIsRemote || bodyIsRemote
    }

    private nonisolated static func isPasswordOrSensitiveEditorTarget(
        inputType: String?,
        selector: String?,
        elementLabel: String?
    ) -> Bool {
        if let inputType = inputType?.lowercased(), !inputType.isEmpty {
            if sensitiveInputTypes.contains(inputType) || inputType.contains("password") {
                return true
            }
        }
        let combined = RedActionSurfaceGuard.sanitizeObfuscation(
            [selector ?? "", elementLabel ?? ""].joined(separator: " ")
        ).lowercased()
        guard !combined.isEmpty else { return false }
        if combined.contains("type=\"password\"")
            || combined.contains("type='password'")
            || combined.contains("type=password")
            || combined.contains("密碼")
            || combined.contains("信用卡")
        {
            return true
        }
        let tokens = tokenizeAsciiWords(combined)
        let passwordTokens: Set<String> = [
            "password", "passwd", "pwd", "passcode", "cvv", "cvc", "cc", "ssn", "otp", "pin", "secret",
        ]
        return tokens.contains { passwordTokens.contains($0) }
    }

    private nonisolated static func evaluateCrossOriginTaint(
        sourceOrigin: String?,
        targetURL: String,
        targetPane: TargetKind
    ) -> (isTainted: Bool, resolvedSourceOrigin: String?) {
        guard let rawSrc = sourceOrigin?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawSrc.isEmpty
        else {
            return (false, nil)
        }
        let lowered = rawSrc.lowercased()
        if lowered == "@sidepanel" || lowered == "sidepanel" {
            return (targetPane != .sidePanel, "@sidepanel")
        }
        if lowered == "@main_tab" || lowered == "@active_tab" || lowered == "main_tab" {
            return (targetPane != .mainTab, "@main_tab")
        }
        let normSource = canonicalOrigin(for: rawSrc)
        let normTarget = canonicalOrigin(for: targetURL)
        return (normSource != normTarget, normSource)
    }

    private nonisolated static func evaluateRemoteActRedRisk(
        action: ActionKind,
        targetURL: String,
        targetPane: TargetKind,
        elementLabel: String?,
        inputType: String?,
        httpMethod: String?,
        value: String?,
        sourceOrigin: String?
    ) -> RemoteRedRiskAssessment {
        guard action != .scroll else {
            return RemoteRedRiskAssessment(
                isRed: false,
                isCrossOriginTaint: false,
                resolvedSourceOrigin: nil,
                detectedReason: "",
                targetURL: targetURL
            )
        }

        var isRed = false
        var reasons: [String] = []

        if let rawInput = inputType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           sensitiveInputTypes.contains(rawInput)
        {
            isRed = true
            reasons.append("sensitive_input:\(rawInput)")
        }

        if let rawMethod = httpMethod?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
           blockedMutatingMethods.contains(rawMethod)
        {
            isRed = true
            reasons.append("http_method:\(rawMethod)")
        }

        let taint = evaluateCrossOriginTaint(
            sourceOrigin: sourceOrigin,
            targetURL: targetURL,
            targetPane: targetPane
        )
        if taint.isTainted {
            isRed = true
            reasons.append("cross_origin_taint")
        }

        if let label = elementLabel, matchesHighRiskPhrase(in: label) {
            isRed = true
            reasons.append("element_label")
        }
        if let val = value, matchesHighRiskPhrase(in: val) {
            isRed = true
            reasons.append("action_value")
        }
        if matchesHighRiskURLPath(targetURL) {
            isRed = true
            reasons.append("high_risk_url")
        }
        if action == .pressKey,
           let key = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           key == "enter" || key == "return"
        {
            isRed = true
            reasons.append("form_submit_enter")
        }

        return RemoteRedRiskAssessment(
            isRed: isRed,
            isCrossOriginTaint: taint.isTainted,
            resolvedSourceOrigin: taint.resolvedSourceOrigin,
            detectedReason: reasons.joined(separator: ","),
            targetURL: targetURL
        )
    }

    private nonisolated static func evaluateRemoteEditorWriteRedRisk(
        targetURL: String,
        mode: EditorWriteMode,
        selector: String?,
        elementLabel: String?
    ) -> RemoteRedRiskAssessment {
        var isRed = false
        var reasons: [String] = []

        if mode == .pasteClipboard {
            isRed = true
            reasons.append("paste_clipboard")
        }
        if let selector, matchesHighRiskPhrase(in: selector) {
            isRed = true
            reasons.append("selector")
        }
        if let elementLabel, matchesHighRiskPhrase(in: elementLabel) {
            isRed = true
            reasons.append("element_label")
        }
        if matchesHighRiskURLPath(targetURL) {
            isRed = true
            reasons.append("high_risk_url")
        }

        return RemoteRedRiskAssessment(
            isRed: isRed,
            isCrossOriginTaint: false,
            resolvedSourceOrigin: nil,
            detectedReason: reasons.joined(separator: ","),
            targetURL: targetURL
        )
    }

    private nonisolated static func evaluateRemoteDslRedRisk(
        dslSource: String,
        activeTargetURL: String
    ) -> RemoteRedRiskAssessment {
        let sanitized = RedActionSurfaceGuard.sanitizeObfuscation(dslSource)
        var isRed = false
        var isCrossOriginTaint = false
        var resolvedSourceOrigin: String?
        var reasons: [String] = []
        var effectiveTargetURL = activeTargetURL

        if matchesHighRiskPhrase(in: sanitized) {
            isRed = true
            reasons.append("dsl_high_risk_keyword")
        }
        if matchesHighRiskURLPath(activeTargetURL) {
            isRed = true
            reasons.append("active_high_risk_url")
        }

        // Detect cross-origin navigation or cross-pane `@sidepanel` transitions inside DSL scripts.
        let lowered = sanitized.lowercased()
        if lowered.contains("@sidepanel") && (lowered.contains("type ") || lowered.contains("click ") || lowered.contains("submit")) {
            isRed = true
            isCrossOriginTaint = true
            resolvedSourceOrigin = "@sidepanel"
            reasons.append("dsl_cross_pane")
        }
        if let regex = try? NSRegularExpression(pattern: #"https?://[^\s"']+"#, options: [.caseInsensitive]) {
            let ns = sanitized as NSString
            let matches = regex.matches(in: sanitized, options: [], range: NSRange(location: 0, length: ns.length))
            for m in matches {
                let candidateURL = ns.substring(with: m.range)
                if matchesHighRiskURLPath(candidateURL) {
                    isRed = true
                    effectiveTargetURL = candidateURL
                    reasons.append("dsl_high_risk_url")
                }
                if !activeTargetURL.isEmpty,
                   canonicalOrigin(for: candidateURL) != canonicalOrigin(for: activeTargetURL)
                {
                    isRed = true
                    isCrossOriginTaint = true
                    resolvedSourceOrigin = canonicalOrigin(for: activeTargetURL)
                    effectiveTargetURL = candidateURL
                    reasons.append("dsl_cross_origin_nav")
                }
            }
        }

        return RemoteRedRiskAssessment(
            isRed: isRed,
            isCrossOriginTaint: isCrossOriginTaint,
            resolvedSourceOrigin: resolvedSourceOrigin,
            detectedReason: reasons.joined(separator: ","),
            targetURL: effectiveTargetURL
        )
    }

    /// Fail-closed check determining whether a DSL script contains any side-effecting statement
    /// (anything other than strictly read-only `wait`, `scroll`, `read`, or comments/blank lines).
    private nonisolated static func dslContainsPotentialSideEffect(_ dslSource: String) -> Bool {
        let readOnlyVerbs: Set<String> = ["wait", "scroll", "read", "sleep"]
        let sanitized = RedActionSurfaceGuard.sanitizeObfuscation(dslSource)

        for rawLine in sanitized.components(separatedBy: .newlines) {
            let trimmedLine = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedLine.isEmpty || trimmedLine.hasPrefix("#") || trimmedLine.hasPrefix("//") {
                continue
            }
            for rawStmt in trimmedLine.split(separator: ";") {
                let stmt = rawStmt.trimmingCharacters(in: .whitespacesAndNewlines)
                if stmt.isEmpty || stmt.hasPrefix("#") || stmt.hasPrefix("//") {
                    continue
                }
                let verb = stmt
                    .split(whereSeparator: { $0.isWhitespace || $0 == "(" })
                    .first
                    .map { String($0).lowercased() } ?? ""
                if !readOnlyVerbs.contains(verb) {
                    return true
                }
            }
        }
        return false
    }

    private nonisolated static func matchesHighRiskPhrase(in rawText: String) -> Bool {
        let sanitized = RedActionSurfaceGuard.sanitizeObfuscation(rawText)
        let lowered = sanitized.lowercased()
        for cjk in highRiskCjkPhrases where lowered.contains(cjk) {
            return true
        }
        let tokens = tokenizeAsciiWords(sanitized)
        for phrase in highRiskAsciiPhrases {
            let phraseTokens = tokenizeAsciiWords(phrase)
            if matchesWordPhrase(tokens: tokens, phrase: phraseTokens) {
                return true
            }
        }
        return false
    }

    private nonisolated static func matchesHighRiskURLPath(_ rawURL: String) -> Bool {
        guard let components = URLComponents(string: rawURL) else { return false }
        let pathAndQuery = [components.path, components.query ?? ""].joined(separator: " ")
        return matchesHighRiskPhrase(in: pathAndQuery)
    }

    private nonisolated static func tokenizeAsciiWords(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x30...0x39).contains(v) || (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) {
                current.append(Character(scalar).lowercased())
            } else if !current.isEmpty {
                tokens.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private nonisolated static func matchesWordPhrase(tokens: [String], phrase: [String]) -> Bool {
        guard !phrase.isEmpty, tokens.count >= phrase.count else { return false }
        if phrase.count == 1 {
            let kw = phrase[0]
            return tokens.contains { $0 == kw || ($0.hasPrefix(kw) && ["s", "es", "d", "ed", "ing", "ment", "tion"].contains(String($0.dropFirst(kw.count)))) }
        }
        let n = phrase.count
        for start in 0...(tokens.count - n) {
            var ok = true
            for offset in 0..<n {
                if tokens[start + offset] != phrase[offset] {
                    ok = false
                    break
                }
            }
            if ok { return true }
        }
        return false
    }

    private nonisolated static func isSensitiveQueryParameterName(_ rawName: String) -> Bool {
        let lower = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        return sensitiveQueryParamNeedles.contains { needle in
            lower == needle || lower.contains(needle)
        }
    }

    private nonisolated static func extractDomain(from rawURL: String) -> String {
        guard let url = URL(string: rawURL), let host = url.host, !host.isEmpty else {
            return rawURL
        }
        return host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    private nonisolated static func canonicalOrigin(for rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
              !host.isEmpty
        else {
            return "opaque:\(trimmed.lowercased())"
        }
        if let port = url.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    private nonisolated static func parseStrictOptionalBool(_ raw: Any?, fieldName: String) throws -> Bool? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let num = raw as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else {
            throw PrismError.DslStaticCheckFailed(message: "Field '\(fieldName)' must be a boolean")
        }
        return num.boolValue
    }

    private nonisolated static func parseRequiredUInt64(_ raw: Any?, fieldName: String) throws -> UInt64 {
        guard let raw, !(raw is NSNull),
              let num = raw as? NSNumber,
              CFGetTypeID(num) != CFBooleanGetTypeID()
        else {
            throw PrismError.DslStaticCheckFailed(message: "Field '\(fieldName)' must be an unsigned integer")
        }
        let intVal = num.int64Value
        guard intVal >= 0, num.doubleValue.rounded(.towardZero) == num.doubleValue else {
            throw PrismError.DslStaticCheckFailed(message: "Field '\(fieldName)' must be a non-negative integer")
        }
        return UInt64(intVal)
    }

    private nonisolated static func parseOptionalUInt64(_ raw: Any?, fieldName: String) throws -> UInt64? {
        guard let raw, !(raw is NSNull) else { return nil }
        return try parseRequiredUInt64(raw, fieldName: fieldName)
    }

    private nonisolated static func encodeJSStringLiteral(_ value: String) -> String {
        let utf8 = Array(value.utf8)
        let required = utf8.withUnsafeBufferPointer { buf -> Int in
            buf.baseAddress?.withMemoryRebound(to: CChar.self, capacity: buf.count) { cPtr in
                prism_cef_js_escape_string_literal(cPtr, buf.count, nil, 0)
            } ?? 0
        }
        if required == 0 {
            return "\"\""
        }
        var outBuf = [CChar](repeating: 0, count: required + 1)
        let written = utf8.withUnsafeBufferPointer { buf -> Int in
            buf.baseAddress?.withMemoryRebound(to: CChar.self, capacity: buf.count) { cPtr in
                outBuf.withUnsafeMutableBufferPointer { dst in
                    prism_cef_js_escape_string_literal(cPtr, buf.count, dst.baseAddress, dst.count)
                }
            } ?? 0
        }
        guard written > 0 else {
            return "\"\""
        }
        let escaped = outBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return "\"\(escaped)\""
    }

    private nonisolated static func encodeJSONString(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return string
    }

    private nonisolated static func extractCdpEvaluationDictionary(from payloadJSON: String?) -> [String: Any]? {
        guard let payloadJSON,
              let data = payloadJSON.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        if let resultObj = root["result"] as? [String: Any],
           let valueObj = resultObj["value"] as? [String: Any]
        {
            return valueObj
        }
        if let valueObj = root["value"] as? [String: Any] {
            return valueObj
        }
        return root
    }

    private nonisolated static func resizeCGImageIfNeeded(_ image: CGImage, maxWidth: Int) -> CGImage {
        let srcW = image.width
        let srcH = image.height
        guard srcW > maxWidth, srcW > 0, srcH > 0 else {
            return image
        }
        let dstW = max(1, maxWidth)
        let dstH = max(1, Int(round(Double(srcH) * Double(dstW) / Double(srcW))))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: dstW,
            height: dstH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
        return ctx.makeImage() ?? image
    }

    private nonisolated static func flattenOpaqueRGB(_ image: CGImage) -> CGImage {
        let w = max(1, image.width)
        let h = max(1, image.height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return image
        }
        ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? image
    }

    private nonisolated static func encodeCGImage(
        _ image: CGImage,
        utTypeIdentifier: String,
        lossyQuality: Double?
    ) -> Data? {
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData as CFMutableData,
            utTypeIdentifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        var properties: [CFString: Any] = [:]
        if let lossyQuality {
            properties[kCGImageDestinationLossyCompressionQuality] = lossyQuality
        }
        CGImageDestinationAddImage(dest, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            return nil
        }
        return mutableData as Data
    }

    // MARK: - Security & Encoding Helpers

    /// Verifies that an HTTP `Host` header strictly addresses loopback (`127.0.0.1`, `localhost`, or `[::1]`)
    /// with an optional valid TCP port.
    public nonisolated static func isStrictLoopbackHostHeader(_ rawHost: String) -> Bool {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("@"),
              !trimmed.contains(where: { $0.isWhitespace })
        else {
            return false
        }

        let hostOnly: String
        let portStr: String?
        if trimmed.hasPrefix("[::1]") {
            hostOnly = "::1"
            let rest = trimmed.dropFirst("[::1]".count)
            if rest.isEmpty {
                portStr = nil
            } else if rest.hasPrefix(":") {
                portStr = String(rest.dropFirst())
            } else {
                return false
            }
        } else {
            let parts = trimmed.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            if parts.count == 1 {
                hostOnly = String(parts[0])
                portStr = nil
            } else if parts.count == 2 {
                hostOnly = String(parts[0])
                portStr = String(parts[1])
            } else {
                return false
            }
        }

        guard hostOnly == "127.0.0.1" || hostOnly == "localhost" || hostOnly == "::1" else {
            return false
        }
        if let portStr {
            guard !portStr.isEmpty,
                  portStr.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }),
                  let port = UInt16(portStr),
                  port > 0
            else {
                return false
            }
        }
        return true
    }

    /// Verifies that an HTTP `Origin` header (when present) targets a strict loopback HTTP(S) origin.
    public nonisolated static func isStrictLoopbackOriginHeader(_ rawOrigin: String) -> Bool {
        let trimmed = rawOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "null" else { return false }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(),
              components.user == nil,
              components.password == nil
        else {
            return false
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    /// Case-insensitive, single-pass full redaction of inline `Authorization:`, `Cookie:`,
    /// `Set-Cookie:`, and `Bearer <token>` credentials (aligned with Rust `prism-mcp` `[CR-2]`).
    public nonisolated static func redactInlineCredentials(in text: String) -> String {
        guard !text.isEmpty else { return text }
        let bytes = Array(text.utf8)
        let count = bytes.count
        var out: [UInt8] = []
        out.reserveCapacity(count)

        let redactedBytes = Array("[REDACTED]".utf8)
        let headerPrefixes: [[UInt8]] = [
            Array("authorization:".utf8),
            Array("set-cookie:".utf8),
            Array("cookie:".utf8),
        ]
        let bearerPrefix = Array("bearer".utf8)

        func matchesASCIICaseInsensitive(at idx: Int, pattern: [UInt8]) -> Bool {
            guard idx + pattern.count <= count else { return false }
            for k in 0..<pattern.count {
                var b = bytes[idx + k]
                if b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z") {
                    b &+= 32
                }
                if b != pattern[k] { return false }
            }
            return true
        }

        func isWordBoundaryBefore(_ idx: Int) -> Bool {
            guard idx > 0 else { return true }
            let prev = bytes[idx - 1]
            let isAlphaNum = (prev >= UInt8(ascii: "a") && prev <= UInt8(ascii: "z"))
                || (prev >= UInt8(ascii: "A") && prev <= UInt8(ascii: "Z"))
                || (prev >= UInt8(ascii: "0") && prev <= UInt8(ascii: "9"))
                || prev == UInt8(ascii: "_") || prev == UInt8(ascii: "-")
            return !isAlphaNum
        }

        var i = 0
        while i < count {
            // 1. Header lines (`Authorization:`, `Set-Cookie:`, `Cookie:`): redact until newline.
            var matchedHeader: [UInt8]?
            if isWordBoundaryBefore(i) {
                for prefix in headerPrefixes {
                    if matchesASCIICaseInsensitive(at: i, pattern: prefix) {
                        matchedHeader = prefix
                        break
                    }
                }
            }
            if let header = matchedHeader {
                out.append(contentsOf: bytes[i..<(i + header.count)])
                out.append(UInt8(ascii: " "))
                out.append(contentsOf: redactedBytes)
                i += header.count
                while i < count && bytes[i] != UInt8(ascii: "\n") && bytes[i] != UInt8(ascii: "\r") {
                    i += 1
                }
                continue
            }

            // 2. Inline `Bearer <token>`: redact token run, skipping already-redacted `[REDACTED]`.
            if isWordBoundaryBefore(i),
               matchesASCIICaseInsensitive(at: i, pattern: bearerPrefix)
            {
                let afterKeyword = i + bearerPrefix.count
                if afterKeyword < count && (bytes[afterKeyword] == UInt8(ascii: " ") || bytes[afterKeyword] == UInt8(ascii: "\t")) {
                    var tokenStart = afterKeyword
                    while tokenStart < count && (bytes[tokenStart] == UInt8(ascii: " ") || bytes[tokenStart] == UInt8(ascii: "\t")) {
                        tokenStart += 1
                    }
                    if tokenStart < count {
                        if matchesASCIICaseInsensitive(at: tokenStart, pattern: Array("[redacted]".utf8)) {
                            let endPos = tokenStart + redactedBytes.count
                            out.append(contentsOf: bytes[i..<endPos])
                            i = endPos
                            continue
                        }
                        var tokenEnd = tokenStart
                        while tokenEnd < count {
                            let b = bytes[tokenEnd]
                            if b == UInt8(ascii: " ") || b == UInt8(ascii: "\t")
                                || b == UInt8(ascii: "\r") || b == UInt8(ascii: "\n")
                                || b == UInt8(ascii: "\"") || b == UInt8(ascii: "'")
                                || b == UInt8(ascii: ",") || b == UInt8(ascii: ";")
                                || b == UInt8(ascii: ")") || b == UInt8(ascii: "}")
                                || b == UInt8(ascii: "]")
                            {
                                break
                            }
                            tokenEnd += 1
                        }
                        if tokenEnd > tokenStart {
                            out.append(contentsOf: bytes[i..<tokenStart])
                            out.append(contentsOf: redactedBytes)
                            i = tokenEnd
                            continue
                        }
                    }
                }
            }

            out.append(bytes[i])
            i += 1
        }

        return String(decoding: out, as: UTF8.self)
    }

    private static func generateRandomHexToken(byteCount: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        guard status == errSecSuccess else {
            throw SessionBridgeServerError.randomTokenGenerationFailed
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    fileprivate nonisolated static let maxDiscoveryFileBytes = 64 * 1024

    fileprivate nonisolated static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count && !a.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= (a[i] ^ b[i])
        }
        return diff == 0
    }

    fileprivate nonisolated static func readDiscoveryFileSnapshot(at fileURL: URL) -> DiscoveryFileSnapshot? {
        let fd = fileURL.path.withCString { cPath in
            Darwin.open(cPath, O_RDONLY | O_NOFOLLOW)
        }
        guard fd >= 0 else {
            return nil
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            return nil
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        guard st.st_size >= 0, st.st_size <= off_t(maxDiscoveryFileBytes) else {
            return nil
        }

        let expectedSize = Int(st.st_size)
        guard expectedSize > 0 else {
            return nil
        }

        var buffer = [UInt8](repeating: 0, count: expectedSize)
        var totalRead = 0
        while totalRead < expectedSize {
            let n = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: totalRead), expectedSize - totalRead)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 {
                break
            }
            totalRead += n
        }

        let data = Data(buffer.prefix(totalRead))
        guard let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawURL = dict["url"] as? String
        else {
            return nil
        }
        let trimmedURL = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else {
            return nil
        }
        let trimmedToken = (dict["token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return DiscoveryFileSnapshot(
            url: trimmedURL,
            token: trimmedToken,
            permissions: st.st_mode & 0o777
        )
    }

    private static func writeDiscoveryFileAtomically(
        urlString: String,
        token: String,
        to destinationURL: URL
    ) throws {
        let fm = FileManager.default
        let dir = destinationURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        }

        let payload: [String: String] = [
            "url": urlString,
            "token": token,
        ]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            throw SessionBridgeServerError.failedToWriteDiscoveryFile("JSON 編碼失敗")
        }

        let tempURL = dir.appendingPathComponent(".session_bridge.\(UUID().uuidString).tmp")
        let fd = tempURL.path.withCString { cPath in
            Darwin.open(cPath, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, mode_t(0o600))
        }
        guard fd >= 0 else {
            throw SessionBridgeServerError.failedToWriteDiscoveryFile("無法建立 0600 暫存檔 (errno=\(errno))")
        }
        defer { _ = Darwin.close(fd) }

        guard Darwin.fchmod(fd, mode_t(0o600)) == 0 else {
            try? fm.removeItem(at: tempURL)
            throw SessionBridgeServerError.failedToWriteDiscoveryFile("無法設定 0600 權限")
        }

        let written: Bool = jsonData.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return false }
            var total = 0
            while total < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: total), rawBuf.count - total)
                if n <= 0 { return false }
                total += n
            }
            return true
        }
        guard written, Darwin.fsync(fd) == 0 else {
            try? fm.removeItem(at: tempURL)
            throw SessionBridgeServerError.failedToWriteDiscoveryFile("寫入或 fsync 失敗")
        }

        let renamed = tempURL.path.withCString { src in
            destinationURL.path.withCString { dst in
                Darwin.rename(src, dst)
            }
        }
        guard renamed == 0 else {
            try? fm.removeItem(at: tempURL)
            throw SessionBridgeServerError.failedToWriteDiscoveryFile("原子 rename 失敗 (errno=\(errno))")
        }
    }

    private static func mapErrorToToolPayload(_ error: Error) -> (statusCode: Int, reason: String, errorCode: String, message: String) {
        if let prismError = error as? PrismError {
            switch prismError {
            case .ZeroAiDomain(let msg):
                return (403, "Forbidden", "ERR_ZERO_AI_DOMAIN", msg)
            case .UserRejectedRedAction(let msg):
                return (403, "Forbidden", "ERR_USER_REJECTED_RED_ACTION", msg)
            case .StaleAxTreeRev(let msg):
                return (409, "Conflict", "ERR_STALE_AXTREE_REV", msg)
            case .TaintCrossOrigin(let msg):
                return (403, "Forbidden", "ERR_TAINT_CROSS_ORIGIN", msg)
            case .SidePanelAiDisabled(let msg):
                return (403, "Forbidden", "ERR_SIDEPANEL_AI_DISABLED", msg)
            case .TargetNotFound(let msg):
                return (404, "Not Found", "ERR_TARGET_NOT_FOUND", msg)
            case .DslStaticCheckFailed(let msg):
                return (400, "Bad Request", "ERR_DSL_STATIC_CHECK_FAILED", msg)
            case .StepBudgetExceeded(let msg):
                return (429, "Too Many Requests", "ERR_STEP_BUDGET_EXCEEDED", msg)
            default:
                return (500, "Internal Server Error", "ERR_INTERNAL", "\(prismError)")
            }
        }
        return (500, "Internal Server Error", "ERR_INTERNAL", error.localizedDescription)
    }

    private static func parseActionKind(_ raw: String) -> ActionKind? {
        switch raw {
        case "click": return .click
        case "type": return .type
        case "scroll": return .scroll
        case "select": return .select
        case "press_key", "presskey": return .pressKey
        case "navigate": return .navigate
        default: return nil
        }
    }

    private static func serializeRiskTier(_ tier: RiskTier) -> String {
        switch tier {
        case .green: return "green"
        case .yellow: return "yellow"
        case .red: return "red"
        }
    }

    private static func parseSidePanelCommand(_ raw: String) -> SidePanelCommand? {
        switch raw {
        case "open": return .open
        case "close": return .close
        case "navigate": return .navigate
        case "toggle_ai_read", "toggleairead": return .toggleAiRead
        default: return nil
        }
    }

    private static func parseShieldMode(_ raw: String) -> ShieldMode? {
        switch raw {
        case "standard": return .standard
        case "aggressive": return .aggressive
        case "paused": return .paused
        default: return nil
        }
    }

    private static func serializeShieldMode(_ mode: ShieldMode) -> String {
        switch mode {
        case .standard: return "standard"
        case .aggressive: return "aggressive"
        case .paused: return "paused"
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func trySet() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if flag { return false }
        flag = true
        return true
    }
}

private final class TimeoutWorkBox: @unchecked Sendable {
    private let lock = NSLock()
    private var workItem: DispatchWorkItem?

    func schedule(
        on queue: DispatchQueue,
        after seconds: TimeInterval,
        block: @escaping @Sendable () -> Void
    ) {
        let item = DispatchWorkItem(block: block)
        lock.lock()
        workItem?.cancel()
        workItem = item
        lock.unlock()
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    func cancel() {
        lock.lock()
        let current = workItem
        workItem = nil
        lock.unlock()
        current?.cancel()
    }

    deinit {
        cancel()
    }
}
