import Combine
import Darwin
import Foundation
import PrismSecurity

// ============================================================================
// Project Prism for macOS — Dual-Channel Remote MCP Tunnel Controller
// ============================================================================
// Supervises an optional local tunnel child process to expose the loopback-only
// `127.0.0.1:<port>` `prism-mcp-server` over HTTPS for cloud/web MCP clients:
//   1. Cloudflare Quick/Named Tunnel (`cloudflared`)
//   2. OpenAI Secure MCP Tunnel (`tunnel-client`)
// Guarantees strict `127.0.0.1:<port>` forwarding, zero zombie child processes
// in `deinit`, and an instant Kill Switch that terminates the tunnel and invokes
// OAuth session token revocation.

/// Supported outbound Remote MCP HTTPS tunnel providers.
public enum RemoteMcpTunnelProvider: String, CaseIterable, Identifiable, Sendable {
    case prismOfficialRelay = "prism_official_relay"
    case cloudflare = "cloudflare"
    case openaiSecureTunnel = "openai_secure_tunnel"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .prismOfficialRelay:
            return "Prism 官方免費固定網域"
        case .cloudflare:
            return "Cloudflare Tunnel（cloudflared）"
        case .openaiSecureTunnel:
            return "OpenAI Secure MCP Tunnel（tunnel-client）"
        }
    }

    public var executableName: String {
        switch self {
        case .prismOfficialRelay:
            return "native-websocket"
        case .cloudflare:
            return "cloudflared"
        case .openaiSecureTunnel:
            return "tunnel-client"
        }
    }
}

/// Fixed-domain remote connection mode selected by the user in Settings -> 本機 MCP.
public enum RemoteMcpFixedDomainMode: String, CaseIterable, Identifiable, Sendable {
    case officialFreeRelay = "official_free_relay"
    case customCloudflareDomain = "custom_cloudflare_domain"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .officialFreeRelay:
            return "Prism 官方免費固定網域（免買網域・免安裝）"
        case .customCloudflareDomain:
            return "自訂網域（Cloudflare Named Tunnel）"
        }
    }
}

/// Runtime snapshot of an active Remote MCP HTTPS Tunnel.
public struct RemoteMcpTunnelStatus: Sendable, Equatable {
    public let provider: RemoteMcpTunnelProvider
    public let publicHostname: String
    public let publicMcpEndpoint: String
    public let localTargetAddress: String
    public let pid: Int32
    public let executablePath: String
    public let tunnelID: String?
    public let isFixedDomain: Bool

    public init(
        provider: RemoteMcpTunnelProvider = .cloudflare,
        publicHostname: String,
        publicMcpEndpoint: String,
        localTargetAddress: String,
        pid: Int32,
        executablePath: String,
        tunnelID: String? = nil,
        isFixedDomain: Bool = false
    ) {
        self.provider = provider
        self.publicHostname = publicHostname
        self.publicMcpEndpoint = publicMcpEndpoint
        self.localTargetAddress = localTargetAddress
        self.pid = pid
        self.executablePath = executablePath
        self.tunnelID = tunnelID
        self.isFixedDomain = isFixedDomain
    }
}

/// Errors raised by `RemoteMcpTunnelController`.
public enum RemoteMcpTunnelError: Error, LocalizedError, Sendable, Equatable {
    case cloudflaredNotFound(searchedPaths: [String])
    case openaiTunnelClientNotFound(searchedPaths: [String])
    case invalidLocalTarget(String)
    case invalidTunnelID(String)
    case invalidPublicHostname(String)
    case missingTunnelToken
    case startupTimedOut(timeoutSeconds: TimeInterval)
    case processExitedPrematurely(status: Int32, detail: String)
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .cloudflaredNotFound:
            return "找不到 cloudflared 執行檔。請先在終端機執行 `brew install cloudflared` 後再啟用 Cloudflare Remote MCP Tunnel。"
        case .openaiTunnelClientNotFound:
            return "找不到 OpenAI Secure MCP Tunnel 執行檔 `tunnel-client`。請先安裝 OpenAI tunnel-client 並確認位於 PATH / Homebrew 路徑後重試。"
        case .invalidLocalTarget(let addr):
            return "Remote Tunnel 僅允許轉發至本機迴圈位址（127.0.0.1:<port>），拒絕：\(addr)"
        case .invalidTunnelID(let tunnelID):
            return "OpenAI Secure MCP Tunnel ID 不合法（僅允許英數字與 -/_，且不可為參數旗標），拒絕：\(tunnelID)"
        case .invalidPublicHostname(let host):
            return "固定公開網域格式不合法（請輸入完整網域名稱，例如 mcp.example.com，不可含協定、埠號、路徑或萬用字元）：\(host)"
        case .missingTunnelToken:
            return "請先在設定中儲存 Cloudflare Named Tunnel Token（將安全儲存於 macOS 鑰匙圈），才能啟動固定網域隧道。"
        case .startupTimedOut(let seconds):
            return "等待 Remote MCP Tunnel 連線就緒逾時（\(Int(seconds)) 秒）。"
        case .processExitedPrematurely(let status, let detail):
            return "Remote Tunnel 子行程提前結束（exit \(status)）：\(detail)"
        case .launchFailed(let reason):
            return "無法啟動 Remote Tunnel 子行程：\(reason)"
        }
    }
}

/// Parsed endpoint & optional tunnel identifier extracted from `tunnel-client` output.
public struct ParsedOpenAiTunnelEndpoint: Sendable, Equatable {
    public let hostname: String
    public let publicMcpEndpoint: String
    public let tunnelID: String?

    public init(hostname: String, publicMcpEndpoint: String, tunnelID: String?) {
        self.hostname = hostname
        self.publicMcpEndpoint = publicMcpEndpoint
        self.tunnelID = tunnelID
    }
}

/// Non-isolated lifecycle owner guaranteeing tunnel child processes are always terminated and reaped in `deinit`.
private final class TunnelProcessLifecycleBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var outputBuffer = Data()
    private static let maxBufferBytes = 32 * 1024

    var isRunning: Bool {
        lock.lock()
        let proc = process
        lock.unlock()
        return proc?.isRunning ?? false
    }

    var terminationStatusIfExited: Int32? {
        lock.lock()
        let proc = process
        lock.unlock()
        guard let proc, !proc.isRunning else { return nil }
        return proc.terminationStatus
    }

    func install(process newProcess: Process, stdoutPipe newStdoutPipe: Pipe?, stderrPipe newStderrPipe: Pipe) {
        terminateAndCleanup()
        lock.lock()
        self.process = newProcess
        self.stdoutPipe = newStdoutPipe
        self.stderrPipe = newStderrPipe
        self.outputBuffer.removeAll(keepingCapacity: false)
        lock.unlock()

        let attachHandler: (Pipe?) -> Void = { [weak self] pipe in
            pipe?.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    return
                }
                self?.appendOutput(chunk)
            }
        }
        attachHandler(newStdoutPipe)
        attachHandler(newStderrPipe)
    }

    func currentOutputText() -> String {
        lock.lock()
        let copy = outputBuffer
        lock.unlock()
        return String(decoding: copy, as: UTF8.self)
    }

    func terminateAndCleanup() {
        lock.lock()
        let proc = process
        let outPipe = stdoutPipe
        let errPipe = stderrPipe
        process = nil
        stdoutPipe = nil
        stderrPipe = nil
        outputBuffer.removeAll(keepingCapacity: false)
        lock.unlock()

        outPipe?.fileHandleForReading.readabilityHandler = nil
        try? outPipe?.fileHandleForReading.close()
        errPipe?.fileHandleForReading.readabilityHandler = nil
        try? errPipe?.fileHandleForReading.close()

        if let proc {
            if proc.isRunning {
                let childPid = proc.processIdentifier
                proc.terminate()
                let deadline = Date().addingTimeInterval(0.4)
                while proc.isRunning && Date() < deadline {
                    usleep(10_000)
                }
                if proc.isRunning && childPid > 0 {
                    _ = Darwin.kill(childPid, SIGKILL)
                }
            }
            proc.waitUntilExit()
        }
    }

    private func appendOutput(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard outputBuffer.count < Self.maxBufferBytes else { return }
        let remaining = Self.maxBufferBytes - outputBuffer.count
        outputBuffer.append(data.prefix(remaining))
    }

    deinit {
        terminateAndCleanup()
    }
}

/// Manages an opt-in supervised Remote MCP HTTPS tunnel (`cloudflared` or OpenAI `tunnel-client`)
/// forwarding strictly to local `127.0.0.1:<port>`.
@MainActor
public final class RemoteMcpTunnelController: ObservableObject {
    public static let shared = RemoteMcpTunnelController()

    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var status: RemoteMcpTunnelStatus?
    @Published public private(set) var activeProvider: RemoteMcpTunnelProvider?
    @Published public private(set) var activeRemoteClientCount: Int = 0
    @Published public private(set) var lastErrorMessage: String?
    @Published public private(set) var lastKillSwitchTriggeredAt: Date?

    /// Optional default session-token revocation hook invoked by `triggerKillSwitch` when no per-call
    /// override closure is supplied (wired to `/oauth/revoke` by host app lifecycle).
    public var defaultTokenRevoker: (() async -> Void)?

    private let explicitExecutablePath: String?
    private let explicitOpenAiExecutablePath: String?
    private let lifecycleBox = TunnelProcessLifecycleBox()
    private let officialRelayClient = PrismOfficialRelayClient()

    public init(
        explicitExecutablePath: String? = nil,
        explicitOpenAiExecutablePath: String? = nil
    ) {
        self.explicitExecutablePath = explicitExecutablePath
        self.explicitOpenAiExecutablePath = explicitOpenAiExecutablePath
    }

    /// Resolves `cloudflared` from explicit path, Homebrew (`/opt/homebrew/bin`), or `/usr/local/bin`.
    public nonisolated static func resolveCloudflaredExecutable(
        explicitPath: String? = nil
    ) -> (url: URL?, searchedPaths: [String]) {
        let fm = FileManager.default
        var candidates: [String] = []
        if let explicitPath, !explicitPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            candidates.append(explicitPath.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/cloudflared",
            "/usr/local/bin/cloudflared",
            "/usr/bin/cloudflared",
        ])
        for path in candidates {
            if fm.isExecutableFile(atPath: path) {
                return (URL(fileURLWithPath: path), candidates)
            }
        }
        return (nil, candidates)
    }

    /// Resolves OpenAI Secure MCP Tunnel `tunnel-client` from explicit path, Homebrew, user bin directories, or PATH.
    public nonisolated static func resolveOpenAiTunnelExecutable(
        explicitPath: String? = nil,
        searchDefaultLocations: Bool = true
    ) -> (url: URL?, searchedPaths: [String]) {
        let fm = FileManager.default
        var candidates: [String] = []
        if let explicitPath, !explicitPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            candidates.append(explicitPath.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if searchDefaultLocations {
            let home = NSHomeDirectory()
            candidates.append(contentsOf: [
                "/opt/homebrew/bin/tunnel-client",
                "/usr/local/bin/tunnel-client",
                "\(home)/.local/bin/tunnel-client",
                "\(home)/.cargo/bin/tunnel-client",
                "/usr/bin/tunnel-client",
            ])
            if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
                for dir in pathEnv.split(separator: ":") {
                    let trimmed = String(dir).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    let candidate = URL(fileURLWithPath: trimmed).appendingPathComponent("tunnel-client").path
                    if !candidates.contains(candidate) {
                        candidates.append(candidate)
                    }
                }
            }
        }
        for path in candidates {
            if fm.isExecutableFile(atPath: path) {
                return (URL(fileURLWithPath: path), candidates)
            }
        }
        return (nil, candidates)
    }

    /// Resolves the appropriate tunnel executable for a given `RemoteMcpTunnelProvider`.
    public nonisolated static func resolveExecutable(
        for provider: RemoteMcpTunnelProvider,
        explicitPath: String? = nil
    ) -> (url: URL?, searchedPaths: [String]) {
        switch provider {
        case .prismOfficialRelay:
            return (nil, [])
        case .cloudflare:
            return resolveCloudflaredExecutable(explicitPath: explicitPath)
        case .openaiSecureTunnel:
            return resolveOpenAiTunnelExecutable(explicitPath: explicitPath)
        }
    }

    /// Normalizes a user-typed fixed domain or full HTTPS URL into a clean lowercase FQDN hostname.
    public nonisolated static func normalizePublicHostname(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("https://") || trimmed.lowercased().hasPrefix("http://") {
            if let comps = URLComponents(string: trimmed), let host = comps.host {
                trimmed = host
            }
        }
        if let slashIdx = trimmed.firstIndex(of: "/") {
            trimmed = String(trimmed[..<slashIdx])
        }
        return trimmed.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
    }

    /// Strict FQDN validator matching Rust `prism_mcp::oauth::validate_public_hostname`.
    public nonisolated static func isValidPublicHostname(_ raw: String) -> Bool {
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !host.isEmpty, host.count <= 253, host.contains(".") else { return false }
        if host.contains("*") || host.contains(":") || host.contains("/") || host.contains("@") {
            return false
        }
        if host.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            return false
        }
        if host == "localhost" || host == "127.0.0.1" || host == "::1" {
            return false
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        // Reject IPv4 literals (all-numeric labels).
        if labels.allSatisfy({ label in label.allSatisfy(\.isNumber) }) {
            return false
        }
        return labels.allSatisfy { label in
            !label.isEmpty
                && label.count <= 63
                && !label.hasPrefix("-")
                && !label.hasSuffix("-")
                && label.unicodeScalars.allSatisfy { s in
                    (s >= "a" && s <= "z") || (s >= "0" && s <= "9") || s == "-"
                }
        }
    }

    /// Detects Cloudflare Named Tunnel edge registration confirmation in `cloudflared` logs.
    public nonisolated static func hasNamedTunnelRegisteredConnection(in logOutput: String) -> Bool {
        let lower = logOutput.lowercased()
        return lower.contains("registered tunnel connection")
            || (lower.contains("connection ") && lower.contains(" registered"))
    }

    /// Validates that an OpenAI Secure MCP Tunnel ID contains only safe identifier characters (`[A-Za-z0-9_-]`),
    /// does not start with `-` (preventing CLI flag injection), and is bounded to 1..128 characters.
    public nonisolated static func isValidTunnelID(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 128, !raw.hasPrefix("-") else {
            return false
        }
        return raw.unicodeScalars.allSatisfy { scalar in
            (scalar >= "A" && scalar <= "Z")
                || (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "_"
                || scalar == "-"
        }
    }

    /// Extracts an assigned Cloudflare Quick Tunnel hostname from `cloudflared` stderr log output.
    public nonisolated static func extractQuickTunnelHostname(from logOutput: String) -> String? {
        let prefix = "https" + "://"
        let pattern = prefix + #"([a-zA-Z0-9-]+\.trycloudflare\.com)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return nil
        }
        let range = NSRange(logOutput.startIndex..<logOutput.endIndex, in: logOutput)
        guard let match = regex.firstMatch(in: logOutput, options: [], range: range),
              match.numberOfRanges >= 2,
              let hostRange = Range(match.range(at: 1), in: logOutput)
        else {
            return nil
        }
        return String(logOutput[hostRange]).lowercased()
    }

    /// Extracts an assigned OpenAI Secure MCP Tunnel HTTPS endpoint and optional `tunnel_id` from process logs.
    /// Rejects loopback addresses, embedded credentials, or non-HTTPS URLs.
    public nonisolated static func extractOpenAiTunnelEndpoint(
        from logOutput: String,
        fallbackTunnelID: String? = nil
    ) -> ParsedOpenAiTunnelEndpoint? {
        let httpsPrefix = "https" + "://"
        let urlPattern = httpsPrefix + #"([a-zA-Z0-9.-]+(?::[0-9]{1,5})?(?:/[a-zA-Z0-9._~:/?#\[\]@!$&'()*+,;=%-]*)?)"#
        guard let urlRegex = try? NSRegularExpression(pattern: urlPattern, options: []) else {
            return nil
        }

        let nsRange = NSRange(logOutput.startIndex..<logOutput.endIndex, in: logOutput)
        let matches = urlRegex.matches(in: logOutput, options: [], range: nsRange)

        var discoveredHost: String?
        var discoveredEndpoint: String?

        for match in matches {
            guard let fullRange = Range(match.range(at: 0), in: logOutput) else { continue }
            var rawCandidate = String(logOutput[fullRange])
            while let last = rawCandidate.last, [".", ",", ")", "]", "\"", "'", "|"].contains(last) {
                rawCandidate.removeLast()
            }
            guard let components = URLComponents(string: rawCandidate),
                  components.scheme?.lowercased() == "https",
                  let host = components.host?.lowercased(),
                  host.contains("."),
                  host != "127.0.0.1",
                  host != "localhost",
                  host != "::1",
                  components.user == nil,
                  components.password == nil
            else {
                continue
            }

            let normalizedEndpoint: String
            if components.path.isEmpty || components.path == "/" {
                normalizedEndpoint = "https://\(host)/mcp"
            } else if components.path.hasSuffix("/mcp") {
                normalizedEndpoint = components.url?.absoluteString ?? "https://\(host)/mcp"
            } else {
                let trimmedPath = components.path.hasSuffix("/")
                    ? String(components.path.dropLast())
                    : components.path
                normalizedEndpoint = "https://\(host)\(trimmedPath)/mcp"
            }

            discoveredHost = host
            discoveredEndpoint = normalizedEndpoint
            break
        }

        guard let hostname = discoveredHost, let endpoint = discoveredEndpoint else {
            return nil
        }

        var discoveredTunnelID: String?
        let idPattern = #"(?:tunnel[_-]?id)\s*[:=]\s*["']?([A-Za-z0-9][A-Za-z0-9_-]{0,127})["']?"#
        if let idRegex = try? NSRegularExpression(pattern: idPattern, options: [.caseInsensitive]),
           let idMatch = idRegex.firstMatch(in: logOutput, options: [], range: nsRange),
           idMatch.numberOfRanges >= 2,
           let idRange = Range(idMatch.range(at: 1), in: logOutput)
        {
            let candidateID = String(logOutput[idRange])
            if isValidTunnelID(candidateID) {
                discoveredTunnelID = candidateID
            }
        }

        let effectiveTunnelID = discoveredTunnelID ?? fallbackTunnelID
        return ParsedOpenAiTunnelEndpoint(
            hostname: hostname,
            publicMcpEndpoint: endpoint,
            tunnelID: effectiveTunnelID
        )
    }

    /// Unified entry point for launching either Cloudflare Tunnel (`cloudflared`)
    /// or OpenAI Secure MCP Tunnel (`tunnel-client`), strictly restricted to `127.0.0.1:<port>`.
    @discardableResult
    public func startTunnel(
        provider: RemoteMcpTunnelProvider,
        localBindAddress: String,
        tunnelID: String? = nil,
        startupTimeoutSeconds: TimeInterval = 15.0
    ) async throws -> RemoteMcpTunnelStatus {
        switch provider {
        case .prismOfficialRelay:
            let (identity, secret) = try PrismOfficialRelayIdentity.loadOrCreate()
            return try await startOfficialRelay(
                localBindAddress: localBindAddress,
                identity: identity,
                secret: secret,
                handshakeTimeoutSeconds: startupTimeoutSeconds
            )
        case .cloudflare:
            return try await startQuickTunnel(
                localBindAddress: localBindAddress,
                startupTimeoutSeconds: startupTimeoutSeconds
            )
        case .openaiSecureTunnel:
            return try await startOpenAiSecureTunnel(
                localBindAddress: localBindAddress,
                tunnelID: tunnelID,
                startupTimeoutSeconds: startupTimeoutSeconds
            )
        }
    }

    /// Starts Project Prism's native zero-dependency WebSocket Relay bound to a permanent per-device
    /// fixed HTTPS endpoint (`https://prism-mcp-relay.gjellerup1857.workers.dev/d/<device_id>/mcp`).
    @discardableResult
    public func startOfficialRelay(
        localBindAddress: String,
        identity: PrismOfficialRelayIdentity,
        secret: RedactedSecretValue,
        handshakeTimeoutSeconds: TimeInterval = 12.0
    ) async throws -> RemoteMcpTunnelStatus {
        stopProcessOnly()
        lastErrorMessage = nil

        guard LocalMcpServerController.isStrictLoopbackBindAddress(localBindAddress) else {
            let err = RemoteMcpTunnelError.invalidLocalTarget(localBindAddress)
            lastErrorMessage = err.localizedDescription
            throw err
        }

        do {
            try await officialRelayClient.connect(
                identity: identity,
                secret: secret,
                localBindAddress: localBindAddress,
                handshakeTimeoutSeconds: handshakeTimeoutSeconds
            )
        } catch {
            officialRelayClient.disconnect()
            lastErrorMessage = error.localizedDescription
            throw error
        }

        let tunnelStatus = RemoteMcpTunnelStatus(
            provider: .prismOfficialRelay,
            publicHostname: identity.relayHostname,
            publicMcpEndpoint: identity.publicMcpEndpointURL,
            localTargetAddress: localBindAddress,
            pid: ProcessInfo.processInfo.processIdentifier,
            executablePath: "native-websocket",
            tunnelID: identity.deviceID,
            isFixedDomain: true
        )
        self.status = tunnelStatus
        self.activeProvider = .prismOfficialRelay
        self.isRunning = true
        return tunnelStatus
    }

    /// Starts a Cloudflare Named Tunnel (`cloudflared tunnel --no-autoupdate run`) bound to a
    /// permanent fixed custom domain. Passes the tunnel token strictly through the `TUNNEL_TOKEN`
    /// child environment variable (NEVER on the command line so `ps` cannot read the secret).
    @discardableResult
    public func startNamedCloudflareTunnel(
        localBindAddress: String,
        publicHostname rawHostname: String,
        tunnelToken rawToken: String,
        startupTimeoutSeconds: TimeInterval = 20.0
    ) async throws -> RemoteMcpTunnelStatus {
        stopProcessOnly()
        lastErrorMessage = nil

        guard LocalMcpServerController.isStrictLoopbackBindAddress(localBindAddress) else {
            let err = RemoteMcpTunnelError.invalidLocalTarget(localBindAddress)
            lastErrorMessage = err.localizedDescription
            throw err
        }

        let hostname = Self.normalizePublicHostname(rawHostname)
        guard Self.isValidPublicHostname(hostname) else {
            let err = RemoteMcpTunnelError.invalidPublicHostname(rawHostname)
            lastErrorMessage = err.localizedDescription
            throw err
        }

        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty,
              !token.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else {
            let err = RemoteMcpTunnelError.missingTunnelToken
            lastErrorMessage = err.localizedDescription
            throw err
        }

        let resolution = Self.resolveCloudflaredExecutable(explicitPath: explicitExecutablePath)
        guard let executableURL = resolution.url else {
            let err = RemoteMcpTunnelError.cloudflaredNotFound(searchedPaths: resolution.searchedPaths)
            lastErrorMessage = err.localizedDescription
            throw err
        }

        let process = Process()
        process.executableURL = executableURL
        // Secret token is supplied exclusively via `TUNNEL_TOKEN` env var (zero argv exposure).
        process.arguments = [
            "tunnel",
            "--no-autoupdate",
            "run",
        ]
        var env = ProcessInfo.processInfo.environment
        env["TUNNEL_TOKEN"] = token
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        lifecycleBox.install(process: process, stdoutPipe: stdoutPipe, stderrPipe: stderrPipe)

        do {
            try process.run()
        } catch {
            lifecycleBox.terminateAndCleanup()
            let err = RemoteMcpTunnelError.launchFailed(error.localizedDescription)
            lastErrorMessage = err.localizedDescription
            throw err
        }

        let deadline = Date().addingTimeInterval(max(2.0, startupTimeoutSeconds))
        var registered = false

        while Date() < deadline {
            let output = lifecycleBox.currentOutputText()
            if Self.hasNamedTunnelRegisteredConnection(in: output) {
                registered = true
                break
            }
            if let exitCode = lifecycleBox.terminationStatusIfExited {
                lifecycleBox.terminateAndCleanup()
                let err = RemoteMcpTunnelError.processExitedPrematurely(
                    status: exitCode,
                    detail: output.trimmingCharacters(in: .whitespacesAndNewlines)
                )
                lastErrorMessage = err.localizedDescription
                throw err
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        guard registered else {
            lifecycleBox.terminateAndCleanup()
            let err = RemoteMcpTunnelError.startupTimedOut(timeoutSeconds: startupTimeoutSeconds)
            lastErrorMessage = err.localizedDescription
            throw err
        }

        let endpoint = "https" + "://\(hostname)/mcp"
        let tunnelStatus = RemoteMcpTunnelStatus(
            provider: .cloudflare,
            publicHostname: hostname,
            publicMcpEndpoint: endpoint,
            localTargetAddress: localBindAddress,
            pid: process.processIdentifier,
            executablePath: executableURL.path,
            tunnelID: nil,
            isFixedDomain: true
        )
        self.status = tunnelStatus
        self.activeProvider = .cloudflare
        self.isRunning = true
        return tunnelStatus
    }

    /// Starts a Cloudflare Quick Tunnel forwarding strictly to `localBindAddress` (`127.0.0.1:<port>`).
    @discardableResult
    public func startQuickTunnel(
        localBindAddress: String,
        startupTimeoutSeconds: TimeInterval = 15.0
    ) async throws -> RemoteMcpTunnelStatus {
        stopAndRevoke()
        lastErrorMessage = nil

        guard LocalMcpServerController.isStrictLoopbackBindAddress(localBindAddress) else {
            let err = RemoteMcpTunnelError.invalidLocalTarget(localBindAddress)
            lastErrorMessage = err.localizedDescription
            throw err
        }

        let resolution = Self.resolveCloudflaredExecutable(explicitPath: explicitExecutablePath)
        guard let executableURL = resolution.url else {
            let err = RemoteMcpTunnelError.cloudflaredNotFound(searchedPaths: resolution.searchedPaths)
            lastErrorMessage = err.localizedDescription
            throw err
        }

        let localURL = "http" + "://\(localBindAddress)"
        let portToken = localBindAddress.split(separator: ":").last.map(String.init) ?? "49200"
        let process = Process()
        process.executableURL = executableURL
        process.arguments = [
            "tunnel",
            "--no-autoupdate",
            "--url", localURL,
            "--http-host-header", "localhost:\(portToken)",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let stderrPipe = Pipe()
        process.standardError = stderrPipe

        lifecycleBox.install(process: process, stdoutPipe: nil, stderrPipe: stderrPipe)

        do {
            try process.run()
        } catch {
            lifecycleBox.terminateAndCleanup()
            let err = RemoteMcpTunnelError.launchFailed(error.localizedDescription)
            lastErrorMessage = err.localizedDescription
            throw err
        }

        let deadline = Date().addingTimeInterval(max(2.0, startupTimeoutSeconds))
        var discoveredHost: String?

        while Date() < deadline {
            let output = lifecycleBox.currentOutputText()
            if let host = Self.extractQuickTunnelHostname(from: output) {
                discoveredHost = host
                break
            }
            if let exitCode = lifecycleBox.terminationStatusIfExited {
                lifecycleBox.terminateAndCleanup()
                let err = RemoteMcpTunnelError.processExitedPrematurely(
                    status: exitCode,
                    detail: output.trimmingCharacters(in: .whitespacesAndNewlines)
                )
                lastErrorMessage = err.localizedDescription
                throw err
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        guard let hostname = discoveredHost else {
            lifecycleBox.terminateAndCleanup()
            let err = RemoteMcpTunnelError.startupTimedOut(timeoutSeconds: startupTimeoutSeconds)
            lastErrorMessage = err.localizedDescription
            throw err
        }

        let endpoint = "https" + "://\(hostname)/mcp"
        let tunnelStatus = RemoteMcpTunnelStatus(
            provider: .cloudflare,
            publicHostname: hostname,
            publicMcpEndpoint: endpoint,
            localTargetAddress: localBindAddress,
            pid: process.processIdentifier,
            executablePath: executableURL.path,
            tunnelID: nil
        )
        self.status = tunnelStatus
        self.activeProvider = .cloudflare
        self.isRunning = true
        return tunnelStatus
    }

    /// Starts an OpenAI Secure MCP Tunnel (`tunnel-client`) forwarding strictly to `localBindAddress` (`127.0.0.1:<port>`).
    @discardableResult
    public func startOpenAiSecureTunnel(
        localBindAddress: String,
        tunnelID: String? = nil,
        startupTimeoutSeconds: TimeInterval = 15.0
    ) async throws -> RemoteMcpTunnelStatus {
        stopAndRevoke()
        lastErrorMessage = nil

        guard LocalMcpServerController.isStrictLoopbackBindAddress(localBindAddress) else {
            let err = RemoteMcpTunnelError.invalidLocalTarget(localBindAddress)
            lastErrorMessage = err.localizedDescription
            throw err
        }

        let sanitizedTunnelID: String?
        if let rawID = tunnelID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawID.isEmpty {
            guard Self.isValidTunnelID(rawID) else {
                let err = RemoteMcpTunnelError.invalidTunnelID(rawID)
                lastErrorMessage = err.localizedDescription
                throw err
            }
            sanitizedTunnelID = rawID
        } else {
            sanitizedTunnelID = nil
        }

        let resolvedExplicit = explicitOpenAiExecutablePath ?? explicitExecutablePath
        let resolution = Self.resolveOpenAiTunnelExecutable(explicitPath: resolvedExplicit)
        guard let executableURL = resolution.url else {
            let err = RemoteMcpTunnelError.openaiTunnelClientNotFound(searchedPaths: resolution.searchedPaths)
            lastErrorMessage = err.localizedDescription
            throw err
        }

        let localURL = "http" + "://\(localBindAddress)"
        var args = ["--target", localURL]
        if let sanitizedTunnelID {
            args.append(contentsOf: ["--tunnel-id", sanitizedTunnelID])
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        lifecycleBox.install(process: process, stdoutPipe: stdoutPipe, stderrPipe: stderrPipe)

        do {
            try process.run()
        } catch {
            lifecycleBox.terminateAndCleanup()
            let err = RemoteMcpTunnelError.launchFailed(error.localizedDescription)
            lastErrorMessage = err.localizedDescription
            throw err
        }

        let deadline = Date().addingTimeInterval(max(2.0, startupTimeoutSeconds))
        var parsedEndpoint: ParsedOpenAiTunnelEndpoint?

        while Date() < deadline {
            let output = lifecycleBox.currentOutputText()
            if let parsed = Self.extractOpenAiTunnelEndpoint(from: output, fallbackTunnelID: sanitizedTunnelID) {
                parsedEndpoint = parsed
                break
            }
            if let exitCode = lifecycleBox.terminationStatusIfExited {
                lifecycleBox.terminateAndCleanup()
                let err = RemoteMcpTunnelError.processExitedPrematurely(
                    status: exitCode,
                    detail: output.trimmingCharacters(in: .whitespacesAndNewlines)
                )
                lastErrorMessage = err.localizedDescription
                throw err
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        guard let endpointInfo = parsedEndpoint else {
            lifecycleBox.terminateAndCleanup()
            let err = RemoteMcpTunnelError.startupTimedOut(timeoutSeconds: startupTimeoutSeconds)
            lastErrorMessage = err.localizedDescription
            throw err
        }

        let tunnelStatus = RemoteMcpTunnelStatus(
            provider: .openaiSecureTunnel,
            publicHostname: endpointInfo.hostname,
            publicMcpEndpoint: endpointInfo.publicMcpEndpoint,
            localTargetAddress: localBindAddress,
            pid: process.processIdentifier,
            executablePath: executableURL.path,
            tunnelID: endpointInfo.tunnelID
        )
        self.status = tunnelStatus
        self.activeProvider = .openaiSecureTunnel
        self.isRunning = true
        return tunnelStatus
    }

    /// Updates the observed number of active authenticated remote MCP clients (clamped to >= 0).
    public func updateActiveRemoteClientCount(_ count: Int) {
        activeRemoteClientCount = max(0, count)
    }

    /// Instant Kill Switch (async): immediately terminates the supervised tunnel child process,
    /// clears active remote client count & state, and invokes the OAuth session token revocation callback.
    public func triggerKillSwitch(revokeSessionTokens: (() async -> Void)? = nil) async {
        // 1. Cut the outbound network tunnel synchronously first so no new remote frames can enter.
        stopAndRevoke()
        lastKillSwitchTriggeredAt = Date()

        // 2. Revoke active OAuth 2.1 session tokens via caller override or wired default revoker.
        if let revokeSessionTokens {
            await revokeSessionTokens()
        } else if let defaultTokenRevoker {
            await defaultTokenRevoker()
        }

        // 3. Re-assert clean disconnected state after async revocation completes.
        if lifecycleBox.isRunning {
            lifecycleBox.terminateAndCleanup()
        }
        isRunning = false
        status = nil
        activeProvider = nil
        activeRemoteClientCount = 0
    }

    /// Cleanly terminates the tunnel child process or native WebSocket during normal app shutdown
    /// WITHOUT invoking OAuth token revocation so fixed-domain clients reconnect automatically on next launch.
    public func stopProcessOnly() {
        officialRelayClient.disconnect()
        lifecycleBox.terminateAndCleanup()
        if isRunning { isRunning = false }
        if status != nil { status = nil }
        if activeProvider != nil { activeProvider = nil }
        if activeRemoteClientCount != 0 { activeRemoteClientCount = 0 }
    }

    /// Synchronous Kill Switch: terminates the active tunnel child process immediately and resets remote client state.
    public func stopAndRevoke() {
        stopProcessOnly()
    }
}

/// Non-secret user preferences for the persistent fixed-domain Cloudflare Named Tunnel.
/// Secret tunnel tokens are NEVER stored here — they live exclusively in macOS Keychain
/// under `SecretKeyIdentifier.cloudflareNamedTunnelToken`.
public struct RemoteMcpFixedDomainPreferences: Sendable, Equatable {
    public static let defaultLocalPort: UInt16 = 49200
    public static let fixedModeKey = "com.projectprism.mcp.remote.fixedMode"
    public static let fixedHostnameKey = "com.projectprism.mcp.remote.fixedHostname"
    public static let fixedLocalPortKey = "com.projectprism.mcp.remote.fixedLocalPort"
    public static let autoStartOnLaunchKey = "com.projectprism.mcp.remote.autoStartOnLaunch"
    public static let desiredActiveKey = "com.projectprism.mcp.remote.desiredActive"

    public var mode: RemoteMcpFixedDomainMode
    public var fixedHostname: String
    public var fixedLocalPort: UInt16
    public var autoStartOnLaunch: Bool
    public var desiredActive: Bool

    public init(
        mode: RemoteMcpFixedDomainMode = .officialFreeRelay,
        fixedHostname: String = "",
        fixedLocalPort: UInt16 = defaultLocalPort,
        autoStartOnLaunch: Bool = true,
        desiredActive: Bool = false
    ) {
        self.mode = mode
        self.fixedHostname = fixedHostname
        self.fixedLocalPort = fixedLocalPort
        self.autoStartOnLaunch = autoStartOnLaunch
        self.desiredActive = desiredActive
    }

    public var normalizedHostname: String {
        RemoteMcpTunnelController.normalizePublicHostname(fixedHostname)
    }

    public var isHostnameValid: Bool {
        RemoteMcpTunnelController.isValidPublicHostname(normalizedHostname)
    }

    public var publicMcpEndpointURL: String? {
        guard isHostnameValid else { return nil }
        return "https://\(normalizedHostname)/mcp"
    }

    public static func load(from userDefaults: UserDefaults? = .standard) -> RemoteMcpFixedDomainPreferences {
        guard let store = userDefaults else {
            return RemoteMcpFixedDomainPreferences()
        }
        let mode: RemoteMcpFixedDomainMode
        if let rawMode = store.string(forKey: fixedModeKey),
           let parsed = RemoteMcpFixedDomainMode(rawValue: rawMode)
        {
            mode = parsed
        } else {
            mode = .officialFreeRelay
        }
        let host = store.string(forKey: fixedHostnameKey) ?? ""
        let rawPort = store.integer(forKey: fixedLocalPortKey)
        let port: UInt16 = (rawPort > 0 && rawPort <= Int(UInt16.max)) ? UInt16(rawPort) : defaultLocalPort
        let autoStart = store.object(forKey: autoStartOnLaunchKey) != nil
            ? store.bool(forKey: autoStartOnLaunchKey)
            : true
        let desiredActive = store.bool(forKey: desiredActiveKey)
        return RemoteMcpFixedDomainPreferences(
            mode: mode,
            fixedHostname: host,
            fixedLocalPort: port,
            autoStartOnLaunch: autoStart,
            desiredActive: desiredActive
        )
    }

    public func save(to userDefaults: UserDefaults? = .standard) {
        guard let store = userDefaults else { return }
        store.set(mode.rawValue, forKey: Self.fixedModeKey)
        store.set(normalizedHostname, forKey: Self.fixedHostnameKey)
        store.set(Int(fixedLocalPort), forKey: Self.fixedLocalPortKey)
        store.set(autoStartOnLaunch, forKey: Self.autoStartOnLaunchKey)
        store.set(desiredActive, forKey: Self.desiredActiveKey)
    }

    public static func setDesiredActive(_ active: Bool, in userDefaults: UserDefaults? = .standard) {
        userDefaults?.set(active, forKey: desiredActiveKey)
    }
}
