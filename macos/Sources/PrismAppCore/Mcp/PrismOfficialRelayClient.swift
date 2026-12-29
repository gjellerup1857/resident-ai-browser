import Foundation
import PrismSecurity
import Security

// ============================================================================
// Project Prism for macOS — Native Zero-Dependency Official Relay WS Client
// ============================================================================
// Connects directly to Project Prism's $0 Cloudflare Workers + SQLite Durable
// Object Relay (`wss://prism-mcp-relay.gjellerup1857.workers.dev/d/<device_id>/connect`)
// using native macOS `URLSessionWebSocketTask`:
// - ZERO external CLI binaries required (`cloudflared` / `tailscale` not needed).
// - Permanent per-device fixed HTTPS endpoint:
//     https://prism-mcp-relay.gjellerup1857.workers.dev/d/<device_id>/mcp
// - 256-bit device secret stored exclusively in macOS Keychain (`SecretKeyIdentifier.prismOfficialRelaySecret`)
//   and transmitted only via `X-Prism-Device-Secret` request header (never URL query).
// - Preserves exact HTTP 302 redirects (`willPerformHTTPRedirection -> nil`) so
//   OAuth 2.1 `/oauth/authorize/decision` callbacks redirect Cloud AI clients cleanly.
// - Sends 25s lightweight `"ping"` frames answered at Cloudflare Edge without waking
//   the hibernating Durable Object, and auto-reconnects seamlessly with exponential backoff.

/// Errors raised by `PrismOfficialRelayClient`.
public enum PrismOfficialRelayError: Error, LocalizedError, Sendable, Equatable {
    case invalidRelayOrigin(String)
    case invalidLocalTarget(String)
    case invalidDeviceIdentity
    case handshakeFailed(String)
    case authenticationRejected

    public var errorDescription: String? {
        switch self {
        case .invalidRelayOrigin(let raw):
            return "官方 Relay 伺服器網址不合法（僅允許 HTTPS）：\(raw)"
        case .invalidLocalTarget(let addr):
            return "Relay 僅允許轉發至本機迴圈位址（127.0.0.1:<port>），拒絕：\(addr)"
        case .invalidDeviceIdentity:
            return "無法產生或讀取裝置固定識別碼與鑰匙圈金鑰。"
        case .handshakeFailed(let detail):
            return "無法連線至 Prism 官方固定網域 Relay：\(detail)"
        case .authenticationRejected:
            return "Prism 官方 Relay 拒絕連線（裝置金鑰驗證失敗）。"
        }
    }
}

/// Persistent per-device identity bound to a permanent `/d/<deviceID>/mcp` path.
public struct PrismOfficialRelayIdentity: Sendable, Equatable {
    public static let defaultRelayBaseURL = "https://prism-mcp-relay.gjellerup1857.workers.dev"
    public static let defaultRelayHostname = "prism-mcp-relay.gjellerup1857.workers.dev"
    public static let deviceIDDefaultsKey = "com.projectprism.mcp.remote.officialDeviceID"

    public let deviceID: String
    public let relayOrigin: String
    public let relayHostname: String

    public init(
        deviceID: String,
        relayOrigin: String = PrismOfficialRelayIdentity.defaultRelayBaseURL,
        relayHostname: String = PrismOfficialRelayIdentity.defaultRelayHostname
    ) {
        self.deviceID = deviceID
        self.relayOrigin = relayOrigin
        self.relayHostname = relayHostname
    }

    public var publicBasePath: String {
        "/d/\(deviceID)"
    }

    public var publicMcpEndpointURL: String {
        "\(relayOrigin)\(publicBasePath)/mcp"
    }

    public var websocketConnectURL: URL? {
        guard var comps = URLComponents(string: relayOrigin) else { return nil }
        switch comps.scheme?.lowercased() {
        case "https":
            comps.scheme = "wss"
        case "http":
            // Loopback `http://127.0.0.1` permitted strictly for local integration tests.
            guard comps.host == "127.0.0.1" || comps.host == "localhost" else { return nil }
            comps.scheme = "ws"
        default:
            return nil
        }
        comps.path = "\(publicBasePath)/connect"
        return comps.url
    }

    public static func isValidDeviceID(_ raw: String) -> Bool {
        guard raw.hasPrefix("d_") else { return false }
        let hexPart = raw.dropFirst(2)
        guard hexPart.count >= 16, hexPart.count <= 32 else { return false }
        return hexPart.unicodeScalars.allSatisfy { s in
            (s >= "0" && s <= "9") || (s >= "a" && s <= "f")
        }
    }

    public static func generateRandomHex(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status != errSecSuccess {
            for idx in bytes.indices {
                bytes[idx] = UInt8.random(in: 0...255)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Loads or creates the permanent `deviceID` in `UserDefaults` (non-secret) and ensures
    /// a matching 256-bit `relaySecret` exists in `PrismKeychainStore` (never in UserDefaults).
    public static func loadOrCreate(
        userDefaults: UserDefaults? = .standard,
        keychainStore: PrismKeychainStore = .system(),
        relayOrigin rawOrigin: String = defaultRelayBaseURL
    ) throws -> (identity: PrismOfficialRelayIdentity, secret: RedactedSecretValue) {
        let normalizedOrigin = rawOrigin
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let comps = URLComponents(string: normalizedOrigin),
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host?.lowercased(),
              !host.isEmpty,
              (scheme == "https" || ((scheme == "http") && (host == "127.0.0.1" || host == "localhost")))
        else {
            throw PrismOfficialRelayError.invalidRelayOrigin(rawOrigin)
        }

        let storedID = userDefaults?.string(forKey: deviceIDDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceID: String
        if let storedID, isValidDeviceID(storedID) {
            deviceID = storedID
        } else {
            let fresh = "d_\(generateRandomHex(byteCount: 12))"
            userDefaults?.set(fresh, forKey: deviceIDDefaultsKey)
            deviceID = fresh
        }

        let secret: RedactedSecretValue
        if let existing = try? keychainStore.getSecret(for: .prismOfficialRelaySecret),
           !existing.exposeUTF8String().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            secret = existing
        } else {
            let generated = generateRandomHex(byteCount: 32)
            let wrapped = RedactedSecretValue(utf8String: generated)
            try keychainStore.setSecret(wrapped, for: .prismOfficialRelaySecret)
            secret = wrapped
        }

        let identity = PrismOfficialRelayIdentity(
            deviceID: deviceID,
            relayOrigin: normalizedOrigin,
            relayHostname: host
        )
        return (identity, secret)
    }
}

private struct RelayHttpRequestFrame: Decodable, Sendable {
    let type: String
    let id: String
    let method: String
    let path: String
    let headers: [String: String]?
    let body_b64: String?
}

private struct RelayHttpResponseFrame: Encodable, Sendable {
    let type: String
    let id: String
    let status: Int
    let headers: [String: String]
    let body_b64: String
}

/// Prevents `URLSession` from automatically following HTTP 301/302/303/307/308 redirects
/// so local OAuth `/oauth/authorize/decision` responses reach the remote browser verbatim.
private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Native Swift 6 WebSocket relay client bridging Cloudflare Workers Durable Objects to local
/// `127.0.0.1:<port>` `prism-mcp-server`.
public final class PrismOfficialRelayClient: @unchecked Sendable {
    private let lock = NSLock()
    private var isStopped = false
    private var activeTask: URLSessionWebSocketTask?
    private var supervisorTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var activeSession: URLSession?
    private let localForwardDelegate = NoRedirectSessionDelegate()
    private lazy var localForwardSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 25
        cfg.timeoutIntervalForResource = 30
        cfg.httpShouldSetCookies = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg, delegate: localForwardDelegate, delegateQueue: nil)
    }()

    public var onConnectionStateChanged: (@Sendable (Bool) -> Void)?

    public init() {}

    deinit {
        disconnect()
    }

    private func withStateLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    public var isConnected: Bool {
        withStateLock {
            !isStopped && (activeTask?.state == .running)
        }
    }

    /// Connects to the official Cloudflare Workers Relay, performs an initial ping/pong handshake
    /// confirming authentication, and starts background message forwarding + auto-reconnect supervision.
    public func connect(
        identity: PrismOfficialRelayIdentity,
        secret: RedactedSecretValue,
        localBindAddress: String,
        handshakeTimeoutSeconds: TimeInterval = 12.0
    ) async throws {
        guard LocalMcpServerController.isStrictLoopbackBindAddress(localBindAddress) else {
            throw PrismOfficialRelayError.invalidLocalTarget(localBindAddress)
        }
        guard let wsURL = identity.websocketConnectURL else {
            throw PrismOfficialRelayError.invalidRelayOrigin(identity.relayOrigin)
        }
        let rawSecret = secret.exposeUTF8String().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawSecret.isEmpty else {
            throw PrismOfficialRelayError.invalidDeviceIdentity
        }

        disconnect()

        withStateLock {
            isStopped = false
        }

        let wsTask = try await establishAuthenticatedWebSocket(
            wsURL: wsURL,
            deviceSecret: rawSecret,
            timeoutSeconds: handshakeTimeoutSeconds
        )

        let wasStoppedDuringConnect = withStateLock { () -> Bool in
            if isStopped { return true }
            activeTask = wsTask
            return false
        }
        if wasStoppedDuringConnect {
            wsTask.cancel(with: .goingAway, reason: nil)
            return
        }

        onConnectionStateChanged?(true)

        startHeartbeatLoop(for: wsTask)
        let supervisor = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.runReceiveAndReconnectLoop(
                initialTask: wsTask,
                wsURL: wsURL,
                deviceSecret: rawSecret,
                relayHost: identity.relayHostname,
                localBindAddress: localBindAddress
            )
        }

        withStateLock {
            supervisorTask = supervisor
        }
    }

    /// Immediately closes the WebSocket channel and stops auto-reconnect loops.
    public func disconnect() {
        let (ws, sup, ping, session) = withStateLock { () -> (URLSessionWebSocketTask?, Task<Void, Never>?, Task<Void, Never>?, URLSession?) in
            isStopped = true
            let result = (activeTask, supervisorTask, pingTask, activeSession)
            activeTask = nil
            supervisorTask = nil
            pingTask = nil
            activeSession = nil
            return result
        }

        ping?.cancel()
        sup?.cancel()
        ws?.cancel(with: .normalClosure, reason: Data("client_disconnected".utf8))
        session?.invalidateAndCancel()
        onConnectionStateChanged?(false)
    }

    private func establishAuthenticatedWebSocket(
        wsURL: URL,
        deviceSecret: String,
        timeoutSeconds: TimeInterval
    ) async throws -> URLSessionWebSocketTask {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = max(5.0, timeoutSeconds)
        cfg.httpShouldSetCookies = false
        let session = URLSession(configuration: cfg)

        var req = URLRequest(url: wsURL)
        req.timeoutInterval = max(5.0, timeoutSeconds)
        req.setValue(deviceSecret, forHTTPHeaderField: "X-Prism-Device-Secret")

        let wsTask = session.webSocketTask(with: req)
        wsTask.maximumMessageSize = 16 * 1024 * 1024
        wsTask.resume()

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await wsTask.send(.string("ping"))
                    let reply = try await wsTask.receive()
                    switch reply {
                    case .string(let text) where text == "pong":
                        return
                    case .string, .data:
                        return
                    @unknown default:
                        return
                    }
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(max(3.0, timeoutSeconds)))
                    throw PrismOfficialRelayError.handshakeFailed("等待官方 Relay 握手逾時")
                }
                _ = try await group.next()
                group.cancelAll()
            }
        } catch {
            wsTask.cancel(with: .abnormalClosure, reason: nil)
            session.invalidateAndCancel()
            if let httpResp = wsTask.response as? HTTPURLResponse,
               (httpResp.statusCode == 401 || httpResp.statusCode == 403)
            {
                throw PrismOfficialRelayError.authenticationRejected
            }
            if let relayErr = error as? PrismOfficialRelayError {
                throw relayErr
            }
            throw PrismOfficialRelayError.handshakeFailed(error.localizedDescription)
        }

        let oldSession = withStateLock { () -> URLSession? in
            let prev = activeSession
            activeSession = session
            return prev
        }
        oldSession?.invalidateAndCancel()

        return wsTask
    }

    private func startHeartbeatLoop(for wsTask: URLSessionWebSocketTask) {
        withStateLock {
            pingTask?.cancel()
            let task = Task.detached(priority: .background) { [weak self, weak wsTask] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(25))
                    guard let self, let wsTask else { return }
                    let stopped = self.withStateLock {
                        self.isStopped || self.activeTask !== wsTask
                    }
                    if stopped { return }
                    do {
                        try await wsTask.send(.string("ping"))
                    } catch {
                        return
                    }
                }
            }
            pingTask = task
        }
    }

    private func runReceiveAndReconnectLoop(
        initialTask: URLSessionWebSocketTask,
        wsURL: URL,
        deviceSecret: String,
        relayHost: String,
        localBindAddress: String
    ) async {
        var currentTask: URLSessionWebSocketTask? = initialTask
        var backoffSeconds: Double = 1.0

        while !Task.isCancelled {
            if withStateLock({ isStopped }) { return }

            if let ws = currentTask {
                do {
                    let message = try await ws.receive()
                    backoffSeconds = 1.0
                    let textPayload: String?
                    switch message {
                    case .string(let s):
                        textPayload = s
                    case .data(let d):
                        textPayload = String(data: d, encoding: .utf8)
                    @unknown default:
                        textPayload = nil
                    }
                    if let textPayload, textPayload != "pong", textPayload != "ping" {
                        Task.detached(priority: .userInitiated) { [weak self, weak ws] in
                            guard let self, let ws else { return }
                            await self.handleIncomingTextFrame(
                                textPayload,
                                on: ws,
                                relayHost: relayHost,
                                localBindAddress: localBindAddress
                            )
                        }
                    }
                    continue
                } catch {
                    ws.cancel(with: .abnormalClosure, reason: nil)
                    currentTask = nil
                    let stillStopped = withStateLock { () -> Bool in
                        if activeTask === ws { activeTask = nil }
                        return isStopped
                    }
                    if stillStopped { return }
                    onConnectionStateChanged?(false)
                }
            }

            // Exponential backoff reconnect loop so sleep/wake or transient edge restarts heal automatically.
            try? await Task.sleep(for: .seconds(backoffSeconds))
            backoffSeconds = min(15.0, backoffSeconds * 2.0)

            if withStateLock({ isStopped }) || Task.isCancelled { return }

            if let reconnected = try? await establishAuthenticatedWebSocket(
                wsURL: wsURL,
                deviceSecret: deviceSecret,
                timeoutSeconds: 12.0
            ) {
                let stoppedNow = withStateLock { () -> Bool in
                    if isStopped { return true }
                    activeTask = reconnected
                    return false
                }
                if stoppedNow {
                    reconnected.cancel(with: .goingAway, reason: nil)
                    return
                }
                currentTask = reconnected
                startHeartbeatLoop(for: reconnected)
                onConnectionStateChanged?(true)
            }
        }
    }

    private func handleIncomingTextFrame(
        _ rawJSON: String,
        on ws: URLSessionWebSocketTask,
        relayHost: String,
        localBindAddress: String
    ) async {
        guard let data = rawJSON.data(using: .utf8),
              let frame = try? JSONDecoder().decode(RelayHttpRequestFrame.self, from: data),
              frame.type == "http_request"
        else {
            return
        }

        let responseFrame = await forwardToLocalMcpServer(
            frame: frame,
            relayHost: relayHost,
            localBindAddress: localBindAddress
        )

        guard let encoded = try? JSONEncoder().encode(responseFrame),
              let jsonText = String(data: encoded, encoding: .utf8)
        else {
            return
        }
        try? await ws.send(.string(jsonText))
    }

    private func forwardToLocalMcpServer(
        frame: RelayHttpRequestFrame,
        relayHost: String,
        localBindAddress: String
    ) async -> RelayHttpResponseFrame {
        let sanitizedPath = frame.path.hasPrefix("/") ? frame.path : "/\(frame.path)"
        guard let targetURL = URL(string: "http://\(localBindAddress)\(sanitizedPath)") else {
            return RelayHttpResponseFrame(
                type: "http_response",
                id: frame.id,
                status: 400,
                headers: ["Content-Type": "application/json; charset=utf-8"],
                body_b64: Data(#"{"error":"invalid_local_path"}"#.utf8).base64EncodedString()
            )
        }

        var req = URLRequest(url: targetURL)
        req.httpMethod = frame.method
        req.timeoutInterval = 25

        if let incomingHeaders = frame.headers {
            for (k, v) in incomingHeaders {
                let lower = k.lowercased()
                // Preserve exact public Host header so `prism-mcp-server` recognizes this request as remote.
                if lower == "host" { continue }
                req.setValue(v, forHTTPHeaderField: k)
            }
        }
        req.setValue(relayHost, forHTTPHeaderField: "Host")

        if let b64 = frame.body_b64, !b64.isEmpty, let bodyData = Data(base64Encoded: b64) {
            req.httpBody = bodyData
        }

        do {
            let (respData, resp) = try await localForwardSession.data(for: req)
            guard let httpResp = resp as? HTTPURLResponse else {
                return RelayHttpResponseFrame(
                    type: "http_response",
                    id: frame.id,
                    status: 502,
                    headers: ["Content-Type": "application/json; charset=utf-8"],
                    body_b64: Data(#"{"error":"non_http_local_response"}"#.utf8).base64EncodedString()
                )
            }

            var outHeaders: [String: String] = [:]
            for (rawKey, rawVal) in httpResp.allHeaderFields {
                let keyStr = String(describing: rawKey)
                let valStr = String(describing: rawVal)
                outHeaders[keyStr] = valStr
            }

            return RelayHttpResponseFrame(
                type: "http_response",
                id: frame.id,
                status: httpResp.statusCode,
                headers: outHeaders,
                body_b64: respData.base64EncodedString()
            )
        } catch {
            let payload = #"{"error":"local_mcp_unreachable"}"#
            return RelayHttpResponseFrame(
                type: "http_response",
                id: frame.id,
                status: 502,
                headers: ["Content-Type": "application/json; charset=utf-8"],
                body_b64: Data(payload.utf8).base64EncodedString()
            )
        }
    }
}
