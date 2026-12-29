import Darwin
import Foundation
import PrismSecurity

/// Non-secret runtime metadata for a live `prism-mcp-server` child process.
///
/// Security invariant:
/// Never includes plaintext Bearer Token material; callers must retrieve tokens via
/// `LocalMcpServerController.readBearerToken()` (`RedactedSecretValue`) or macOS Keychain.
public struct LocalMcpServerStatus: Sendable, Equatable {
    public let boundAddress: String
    public let endpointURL: URL
    public let tokenFilePath: String
    public let pid: Int32
    public let executablePath: String

    public init(
        boundAddress: String,
        endpointURL: URL,
        tokenFilePath: String,
        pid: Int32,
        executablePath: String
    ) {
        self.boundAddress = boundAddress
        self.endpointURL = endpointURL
        self.tokenFilePath = tokenFilePath
        self.pid = pid
        self.executablePath = executablePath
    }
}

/// Errors raised while locating, starting, or reading credentials for the local `prism-mcp-server`.
public enum LocalMcpServerError: Error, LocalizedError, Sendable, Equatable {
    case binaryNotFound(searchedPaths: [String])
    case startupTimedOut(timeoutSeconds: TimeInterval, diagnosticSummary: String)
    case processExitedPrematurely(terminationStatus: Int32, diagnosticSummary: String)
    case invalidReadyFile(reason: String)
    case insecureBindAddress(String)
    case insecureTokenFile(path: String, reason: String)
    case tokenFileUnavailable(String)
    case serverNotRunning
    case processLaunchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound(let paths):
            return "找不到可執行的 prism-mcp-server 二進位（已搜尋 \(paths.count) 處路徑）。"
        case .startupTimedOut(let timeout, let diagnostic):
            if diagnostic.isEmpty {
                return "本機 prism-mcp-server 啟動逾時（超過 \(Int(timeout)) 秒仍未就緒）。"
            }
            return "本機 prism-mcp-server 啟動逾時（\(Int(timeout)) 秒）：\(diagnostic)"
        case .processExitedPrematurely(let status, let diagnostic):
            if diagnostic.isEmpty {
                return "本機 prism-mcp-server 提前結束（exit code \(status)）。"
            }
            return "本機 prism-mcp-server 提前結束（exit code \(status)）：\(diagnostic)"
        case .invalidReadyFile(let reason):
            return "無法解析 prism-mcp-server 就緒檔案：\(reason)"
        case .insecureBindAddress(let addr):
            return "拒絕非本機迴圈綁定位址（僅允許 127.0.0.1）：\(addr)"
        case .insecureTokenFile(let path, let reason):
            return "MCP Token 隔離檔安全性驗證失敗（\(path)）：\(reason)"
        case .tokenFileUnavailable(let path):
            return "無法讀取 MCP Bearer Token 隔離檔：\(path)"
        case .serverNotRunning:
            return "本機 prism-mcp-server 尚未啟動。"
        case .processLaunchFailed(let reason):
            return "無法啟動 prism-mcp-server 子行程：\(reason)"
        }
    }
}

private struct ReadyFilePayload: Decodable {
    let bindAddr: String
    let tokenFile: String
    let pid: Int32?

    enum CodingKeys: String, CodingKey {
        case bindAddr = "bind_addr"
        case tokenFile = "token_file"
        case pid
    }
}

/// Non-isolated lifecycle owner guaranteeing `prism-mcp-server` is always terminated and reaped
/// in `deinit` (Swift 6 strict concurrency safe, zero zombie child processes).
private final class McpProcessLifecycleBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var stderrPipe: Pipe?
    private var stderrBuffer = Data()
    private var readyFileURL: URL?
    private var ephemeralDirectoryURL: URL?

    private static let maxDiagnosticBytes = 4096

    var isRunning: Bool {
        lock.lock()
        let proc = process
        lock.unlock()
        return proc?.isRunning ?? false
    }

    var pid: Int32? {
        lock.lock()
        let proc = process
        lock.unlock()
        guard let proc, proc.isRunning else { return nil }
        return proc.processIdentifier
    }

    var terminationStatusIfExited: Int32? {
        lock.lock()
        let proc = process
        lock.unlock()
        guard let proc, !proc.isRunning else { return nil }
        return proc.terminationStatus
    }

    func install(
        process newProcess: Process,
        stderrPipe newPipe: Pipe,
        readyFileURL newReadyFile: URL,
        ephemeralDirectoryURL newEphemeralDir: URL?
    ) {
        terminateAndCleanup()

        lock.lock()
        self.process = newProcess
        self.stderrPipe = newPipe
        self.stderrBuffer.removeAll(keepingCapacity: false)
        self.readyFileURL = newReadyFile
        self.ephemeralDirectoryURL = newEphemeralDir
        lock.unlock()

        newPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self?.appendStderrChunk(chunk)
        }
    }

    func clearReadyFileOnly() {
        lock.lock()
        let ready = readyFileURL
        readyFileURL = nil
        lock.unlock()

        if let ready {
            try? FileManager.default.removeItem(at: ready)
        }
    }

    func sanitizedDiagnosticSummary() -> String {
        lock.lock()
        let snapshot = stderrBuffer
        lock.unlock()
        guard !snapshot.isEmpty else { return "" }
        let raw = String(decoding: snapshot, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Self.redactPotentialSecrets(in: raw)
    }

    func terminateAndCleanup() {
        lock.lock()
        let proc = process
        let pipe = stderrPipe
        let ready = readyFileURL
        let ephemeralDir = ephemeralDirectoryURL
        process = nil
        stderrPipe = nil
        readyFileURL = nil
        ephemeralDirectoryURL = nil
        stderrBuffer.removeAll(keepingCapacity: false)
        lock.unlock()

        pipe?.fileHandleForReading.readabilityHandler = nil
        try? pipe?.fileHandleForReading.close()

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

        if let ready {
            try? FileManager.default.removeItem(at: ready)
        }
        if let ephemeralDir {
            try? FileManager.default.removeItem(at: ephemeralDir)
        }
    }

    private func appendStderrChunk(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard stderrBuffer.count < Self.maxDiagnosticBytes else { return }
        let remaining = Self.maxDiagnosticBytes - stderrBuffer.count
        stderrBuffer.append(data.prefix(remaining))
    }

    /// Defense-in-depth scrubbing to guarantee diagnostic messages never surface bearer tokens.
    private static func redactPotentialSecrets(in text: String) -> String {
        let patterns = [
            #"(?i)Bearer\s+[A-Za-z0-9\-._~+/=]{8,}"#,
            #"\b[0-9a-fA-F]{48,}\b"#,
        ]
        var sanitized = text
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
                let range = NSRange(sanitized.startIndex..<sanitized.endIndex, in: sanitized)
                sanitized = regex.stringByReplacingMatches(
                    in: sanitized,
                    options: [],
                    range: range,
                    withTemplate: "Bearer \(RedactedSecretValue.redactedPlaceholder)"
                )
            }
        }
        return sanitized
    }

    deinit {
        terminateAndCleanup()
    }
}

/// Manages the lifecycle of the native local `prism-mcp-server` child process (`127.0.0.1` HTTP),
/// verifies strict `0600` Bearer Token isolation, and optionally syncs tokens to macOS Keychain.
///
/// Security invariants:
/// - Loopback-only (`127.0.0.1:<port>`): rejects any non-loopback address reported in `--ready-file`.
/// - Token handling uses `RedactedSecretValue` exclusively and NEVER prints plaintext tokens to logs.
/// - Automatically terminates and reaps the child process in `deinit` to prevent orphan/zombie servers.
@MainActor
public final class LocalMcpServerController: ObservableObject {
    public static let shared = LocalMcpServerController()
    public static let binaryName = "prism-mcp-server"
    public static let stdioBinaryName = "prism-mcp-stdio"

    private struct LaunchConfiguration: Sendable {
        let port: UInt16
        let dataDir: String?
        let zeroAiConfigPath: String?
        let seedDemoTargets: Bool
        let tokenFilePath: String?
        let enableExtensions: Bool
        let customToolsFilePath: String?
        let sessionBridgeFilePath: String?
        let autoStartSessionBridge: Bool
        let publicBasePath: String?
        let oauthStateFilePath: String?
        let startupTimeoutSeconds: TimeInterval
    }

    private struct WeakControllerBox {
        weak var controller: LocalMcpServerController?
    }

    private static var trackedControllers: [WeakControllerBox] = []

    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var boundAddress: String?
    @Published public private(set) var tokenFilePath: String?
    @Published public private(set) var serverPID: Int32?
    @Published public private(set) var lastExecutablePath: String?
    @Published public private(set) var keychainSyncSucceeded: Bool = false
    @Published public private(set) var extensionsEnabled: Bool = false
    @Published public private(set) var sessionBridgeAddress: String?
    @Published public private(set) var remotePublicHost: String?

    public var endpointURL: URL? {
        guard let boundAddress else { return nil }
        return URL(string: "http://\(boundAddress)/mcp")
    }

    private let explicitExecutablePath: String?
    private var keychainStore: PrismKeychainStore?
    private let sessionBridgeServer: AuthenticatedSessionBridgeServer
    private var didStartOwnedSessionBridge: Bool = false
    private var lastLaunchConfiguration: LaunchConfiguration?
    private let lifecycleBox = McpProcessLifecycleBox()

    public init(
        executablePath: String? = nil,
        keychainStore: PrismKeychainStore? = nil,
        sessionBridgeServer: AuthenticatedSessionBridgeServer = .shared
    ) {
        self.explicitExecutablePath = executablePath
        self.keychainStore = keychainStore
        self.sessionBridgeServer = sessionBridgeServer
        Self.registerController(self)
    }

    /// Associates a Keychain store with this controller (used to wire `LocalMcpServerController.shared`
    /// during native macOS app startup without touching Keychain in unit tests).
    public func configureKeychainStore(_ store: PrismKeychainStore) {
        self.keychainStore = store
    }

    private static func registerController(_ controller: LocalMcpServerController) {
        trackedControllers.removeAll { $0.controller == nil }
        if !trackedControllers.contains(where: { $0.controller === controller }) {
            trackedControllers.append(WeakControllerBox(controller: controller))
        }
    }

    /// Resolves the `prism-mcp-server` binary using the canonical search priority:
    /// 1. Explicit injected path (if provided)
    /// 2. Sibling binary beside `Bundle.main.executableURL` (`.app/Contents/MacOS/prism-mcp-server`)
    /// 3. Development workspace `target/release/prism-mcp-server`, then `target/debug/prism-mcp-server`
    public static func resolveExecutableURL(
        explicitPath: String? = nil,
        bundleExecutableURL: URL? = Bundle.main.executableURL,
        searchRoots: [URL]? = nil
    ) -> (url: URL?, searchedPaths: [String]) {
        resolveBinaryURL(
            named: binaryName,
            explicitPath: explicitPath,
            bundleExecutableURL: bundleExecutableURL,
            searchRoots: searchRoots
        )
    }

    /// Resolves the standalone zero-argument `prism-mcp-stdio` relay binary using the same search priority.
    public static func resolveStdioExecutableURL(
        explicitPath: String? = nil,
        bundleExecutableURL: URL? = Bundle.main.executableURL,
        searchRoots: [URL]? = nil
    ) -> (url: URL?, searchedPaths: [String]) {
        resolveBinaryURL(
            named: stdioBinaryName,
            explicitPath: explicitPath,
            bundleExecutableURL: bundleExecutableURL,
            searchRoots: searchRoots
        )
    }

    private static func resolveBinaryURL(
        named targetBinaryName: String,
        explicitPath: String? = nil,
        bundleExecutableURL: URL? = Bundle.main.executableURL,
        searchRoots: [URL]? = nil
    ) -> (url: URL?, searchedPaths: [String]) {
        let fm = FileManager.default
        var searched: [String] = []
        var seen = Set<String>()

        func checkCandidate(_ url: URL) -> URL? {
            let standardized = url.standardizedFileURL
            let path = standardized.path
            if seen.insert(path).inserted {
                searched.append(path)
            }
            return fm.isExecutableFile(atPath: path) ? standardized : nil
        }

        // Priority 1: Explicit injected path.
        if let explicitPath {
            let trimmed = explicitPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let found = checkCandidate(URL(fileURLWithPath: trimmed)) {
                return (found, searched)
            }
        }

        // Priority 2: Sibling binary beside `Bundle.main.executableURL`.
        if let bundleExec = bundleExecutableURL {
            let sibling = bundleExec
                .deletingLastPathComponent()
                .appendingPathComponent(targetBinaryName)
            if let found = checkCandidate(sibling) {
                return (found, searched)
            }
        }

        // Priority 3: Development Cargo output (`target/release/` preferred over `target/debug/`).
        let roots = searchRoots ?? [
            URL(fileURLWithPath: fm.currentDirectoryPath),
            URL(fileURLWithPath: #filePath).deletingLastPathComponent(),
        ]

        var workspaceRoots: [URL] = []
        var visitedDirs = Set<String>()
        for root in roots {
            var current = root.standardizedFileURL
            for _ in 0..<8 {
                if visitedDirs.insert(current.path).inserted {
                    workspaceRoots.append(current)
                }
                let parent = current.deletingLastPathComponent()
                if parent.path == current.path {
                    break
                }
                current = parent
            }
        }

        for dir in workspaceRoots {
            let releaseCandidate = dir
                .appendingPathComponent("target", isDirectory: true)
                .appendingPathComponent("release", isDirectory: true)
                .appendingPathComponent(targetBinaryName)
            if let found = checkCandidate(releaseCandidate) {
                return (found, searched)
            }
        }

        for dir in workspaceRoots {
            let debugCandidate = dir
                .appendingPathComponent("target", isDirectory: true)
                .appendingPathComponent("debug", isDirectory: true)
                .appendingPathComponent(targetBinaryName)
            if let found = checkCandidate(debugCandidate) {
                return (found, searched)
            }
        }

        return (nil, searched)
    }

    /// Default `0600` OAuth 2.1 persisted state file path inside `dataDir` so fixed-domain remote
    /// clients (e.g. ChatGPT) remain authorized seamlessly across Prism restarts until Kill Switch.
    public nonisolated static func defaultRemoteOAuthStateFilePath(dataDir: String?) -> String? {
        let trimmed = dataDir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty, trimmed != ":memory:" else { return nil }
        return URL(fileURLWithPath: trimmed, isDirectory: true)
            .appendingPathComponent("remote-oauth-state.json")
            .path
    }

    /// Starts `prism-mcp-server` in loopback-only Streamable HTTP mode (`127.0.0.1:<port>`),
    /// awaits the atomic `--ready-file`, validates `0600` token permissions, and optionally syncs
    /// the bearer token (wrapped in `RedactedSecretValue`) into macOS Keychain.
    @discardableResult
    public func startHttpServer(
        port: UInt16 = 0,
        dataDir: String? = nil,
        zeroAiConfigPath: String? = nil,
        seedDemoTargets: Bool = false,
        tokenFilePath explicitTokenFilePath: String? = nil,
        enableExtensions: Bool = false,
        customToolsFilePath: String? = nil,
        sessionBridgeFilePath explicitSessionBridgeFilePath: String? = nil,
        autoStartSessionBridge: Bool = false,
        remotePublicHost: String? = nil,
        publicBasePath: String? = nil,
        oauthStateFilePath explicitOAuthStateFilePath: String? = nil,
        startupTimeoutSeconds: TimeInterval = 10.0
    ) async throws -> LocalMcpServerStatus {
        stop()

        let resolution = Self.resolveExecutableURL(explicitPath: explicitExecutablePath)
        guard let executableURL = resolution.url else {
            throw LocalMcpServerError.binaryNotFound(searchedPaths: resolution.searchedPaths)
        }

        let fm = FileManager.default
        let resolvedDataDir = dataDir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ":memory:"
        let useEphemeralDir = resolvedDataDir.isEmpty || resolvedDataDir == ":memory:"

        var ephemeralDir: URL?
        let runtimeDir: URL
        if useEphemeralDir {
            let tempDir = fm.temporaryDirectory
                .appendingPathComponent("prism-mcp-runtime-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
            ephemeralDir = tempDir
            runtimeDir = tempDir
        } else {
            let dirURL = URL(fileURLWithPath: resolvedDataDir, isDirectory: true)
            if !fm.fileExists(atPath: dirURL.path) {
                try fm.createDirectory(
                    at: dirURL,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
                )
            }
            runtimeDir = dirURL
        }

        let effectiveTokenFilePath: String
        if let explicitTokenFilePath, !explicitTokenFilePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            effectiveTokenFilePath = explicitTokenFilePath
        } else {
            effectiveTokenFilePath = runtimeDir.appendingPathComponent("mcp-bearer.token").path
        }

        let readyFileURL = runtimeDir
            .appendingPathComponent(".mcp-ready-\(UUID().uuidString).json")
        if fm.fileExists(atPath: readyFileURL.path) {
            try? fm.removeItem(at: readyFileURL)
        }

        var resolvedSessionBridgePath = explicitSessionBridgeFilePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        if autoStartSessionBridge {
            let targetBridgeFile = resolvedSessionBridgePath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
                ?? (useEphemeralDir ? runtimeDir.appendingPathComponent("session_bridge.json") : AuthenticatedSessionBridgeServer.defaultDiscoveryFileURL())
            if !sessionBridgeServer.isRunning {
                let bridgeStatus = try await sessionBridgeServer.start(port: 0, discoveryFileURL: targetBridgeFile)
                didStartOwnedSessionBridge = true
                sessionBridgeAddress = bridgeStatus.boundAddress
                resolvedSessionBridgePath = bridgeStatus.discoveryFilePath
            } else {
                _ = sessionBridgeServer.ensureDiscoveryFilePresentIfRunning()
                sessionBridgeAddress = sessionBridgeServer.boundAddress
                resolvedSessionBridgePath = sessionBridgeServer.discoveryFilePath
            }
        }

        var args: [String] = [
            "--transport", "http",
            "--port", String(port),
            "--data-dir", resolvedDataDir.isEmpty ? ":memory:" : resolvedDataDir,
            "--token-file", effectiveTokenFilePath,
            "--ready-file", readyFileURL.path,
        ]

        if enableExtensions {
            args.append("--enable-extensions")
        }

        if let customToolsPath = customToolsFilePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !customToolsPath.isEmpty
        {
            args.append(contentsOf: ["--custom-tools-file", customToolsPath])
        }

        if let bridgePath = resolvedSessionBridgePath, !bridgePath.isEmpty {
            args.append(contentsOf: ["--session-bridge-file", bridgePath])
        }

        let trimmedRemoteHost = remotePublicHost?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBasePath = publicBasePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedOAuthStateFile: String?
        if let host = trimmedRemoteHost, !host.isEmpty {
            args.append(contentsOf: ["--remote-mode", "--allowed-public-host", host])
            if let basePath = trimmedBasePath, !basePath.isEmpty {
                args.append(contentsOf: ["--public-base-path", basePath])
            }
            if let explicit = explicitOAuthStateFilePath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicit.isEmpty
            {
                resolvedOAuthStateFile = explicit
            } else {
                resolvedOAuthStateFile = Self.defaultRemoteOAuthStateFilePath(dataDir: resolvedDataDir)
            }
            if let statePath = resolvedOAuthStateFile {
                args.append(contentsOf: ["--oauth-state-file", statePath])
            }
            self.remotePublicHost = host
        } else {
            resolvedOAuthStateFile = nil
            self.remotePublicHost = nil
        }

        let currentPID = ProcessInfo.processInfo.processIdentifier
        if currentPID > 1 {
            args.append(contentsOf: ["--parent-pid", String(currentPID)])
        }

        if let zeroAiConfigPath {
            let trimmedZeroAi = zeroAiConfigPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedZeroAi.isEmpty && fm.isReadableFile(atPath: trimmedZeroAi) {
                args.append(contentsOf: ["--zero-ai-config", trimmedZeroAi])
            }
        }

        if seedDemoTargets {
            args.append("--seed-demo-targets")
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let stderrPipe = Pipe()
        process.standardError = stderrPipe

        lifecycleBox.install(
            process: process,
            stderrPipe: stderrPipe,
            readyFileURL: readyFileURL,
            ephemeralDirectoryURL: ephemeralDir
        )

        do {
            try process.run()
        } catch {
            lifecycleBox.terminateAndCleanup()
            throw LocalMcpServerError.processLaunchFailed(error.localizedDescription)
        }

        // Poll for the atomic `--ready-file` with short async sleeps until ready or timeout.
        let timeout = max(0.5, startupTimeoutSeconds)
        let deadline = Date().addingTimeInterval(timeout)
        var readyPayload: ReadyFilePayload?

        while Date() < deadline {
            if let data = try? Data(contentsOf: readyFileURL), !data.isEmpty {
                if let decoded = try? JSONDecoder().decode(ReadyFilePayload.self, from: data) {
                    readyPayload = decoded
                    break
                }
            }

            if let exitStatus = lifecycleBox.terminationStatusIfExited {
                let diagnostic = lifecycleBox.sanitizedDiagnosticSummary()
                lifecycleBox.terminateAndCleanup()
                throw LocalMcpServerError.processExitedPrematurely(
                    terminationStatus: exitStatus,
                    diagnosticSummary: diagnostic
                )
            }

            try await Task.sleep(for: .milliseconds(25))
        }

        guard let payload = readyPayload else {
            let diagnostic = lifecycleBox.sanitizedDiagnosticSummary()
            lifecycleBox.terminateAndCleanup()
            throw LocalMcpServerError.startupTimedOut(
                timeoutSeconds: timeout,
                diagnosticSummary: diagnostic
            )
        }

        lifecycleBox.clearReadyFileOnly()

        guard Self.isStrictLoopbackBindAddress(payload.bindAddr),
              let endpointURL = URL(string: "http://\(payload.bindAddr)/mcp")
        else {
            lifecycleBox.terminateAndCleanup()
            throw LocalMcpServerError.insecureBindAddress(payload.bindAddr)
        }

        // Validate that the token file exists as a regular file with strict 0600 permissions.
        let tokenValue: RedactedSecretValue
        do {
            tokenValue = try Self.loadVerifiedToken(fromPath: payload.tokenFile)
        } catch {
            lifecycleBox.terminateAndCleanup()
            throw error
        }

        var syncedKeychain = false
        if let keychainStore {
            if (try? keychainStore.setSecret(tokenValue, for: .localMcpBearerToken)) != nil {
                syncedKeychain = true
            }
        }

        let resolvedPID = payload.pid ?? process.processIdentifier
        self.boundAddress = payload.bindAddr
        self.tokenFilePath = payload.tokenFile
        self.serverPID = resolvedPID
        self.lastExecutablePath = executableURL.path
        self.keychainSyncSucceeded = syncedKeychain
        self.extensionsEnabled = enableExtensions
        self.isRunning = lifecycleBox.isRunning
        self.lastLaunchConfiguration = LaunchConfiguration(
            port: port,
            dataDir: dataDir,
            zeroAiConfigPath: zeroAiConfigPath,
            seedDemoTargets: seedDemoTargets,
            tokenFilePath: explicitTokenFilePath,
            enableExtensions: enableExtensions,
            customToolsFilePath: customToolsFilePath,
            sessionBridgeFilePath: explicitSessionBridgeFilePath,
            autoStartSessionBridge: autoStartSessionBridge,
            publicBasePath: trimmedBasePath,
            oauthStateFilePath: resolvedOAuthStateFile,
            startupTimeoutSeconds: startupTimeoutSeconds
        )

        let status = LocalMcpServerStatus(
            boundAddress: payload.bindAddr,
            endpointURL: endpointURL,
            tokenFilePath: payload.tokenFile,
            pid: resolvedPID,
            executablePath: executableURL.path
        )

        if self === Self.shared {
            let remoteEndpoint = RemoteMcpTunnelController.shared.isRunning
                ? RemoteMcpTunnelController.shared.status?.publicMcpEndpoint
                : (trimmedRemoteHost.map { "https://\($0)\(trimmedBasePath ?? "")/mcp" })
            OraMcpClientManager.shared.syncBuiltInPrismBrowserMcp(
                endpointURL: endpointURL,
                bearerToken: tokenValue,
                remotePublicEndpoint: remoteEndpoint
            )
            Task { @MainActor in
                _ = try? await OraMcpClientManager.shared.testConnectionAndSyncTools(
                    serverID: OraMcpClientManager.builtInPrismBrowserServerID
                )
            }
        }

        return status
    }

    /// Reads the active `0600` Bearer Token wrapped in `RedactedSecretValue` so it can never be
    /// printed accidentally via string interpolation, `print()`, or `Mirror`.
    public func readBearerToken() throws -> RedactedSecretValue {
        guard isRunning, lifecycleBox.isRunning, let tokenFilePath else {
            throw LocalMcpServerError.serverNotRunning
        }
        return try Self.loadVerifiedToken(fromPath: tokenFilePath)
    }

    /// Reads the active `0600` Bearer Token and persists it to `keychainStore` under `.localMcpBearerToken`.
    @discardableResult
    public func syncBearerTokenToKeychain(_ store: PrismKeychainStore) throws -> RedactedSecretValue {
        let token = try readBearerToken()
        try store.setSecret(token, for: .localMcpBearerToken)
        keychainSyncSucceeded = true
        return token
    }

    /// Immediately terminates any active `--remote-mode` `prism-mcp-server` process so every
    /// in-memory OAuth 2.1 session token and dynamic client registration is revoked instantly,
    /// then gracefully restarts in strict loopback-only (`127.0.0.1`) non-remote mode.
    /// If the server was not running, guarantees a clean stopped state without launching a process.
    public func revokeRemoteSessionsAndDisableRemoteMode() async {
        if self === Self.shared {
            Self.trackedControllers.removeAll { $0.controller == nil }
            let peerControllers = Self.trackedControllers
                .compactMap(\.controller)
                .filter { $0 !== self && $0.remotePublicHost != nil }
            for peer in peerControllers {
                await peer.revokeRemoteSessionsAndDisableRemoteMode()
            }
        }

        let wasAlive = isRunning || lifecycleBox.isRunning
        let wasRemoteMode = remotePublicHost != nil
        let previousBoundPort: UInt16? = boundAddress
            .flatMap { $0.split(separator: ":").last }
            .flatMap { UInt16($0) }
        let savedConfig = lastLaunchConfiguration

        // Wipe any persisted 0600 Remote OAuth state file so Kill Switch permanently revokes all tokens.
        if let persistedPath = savedConfig?.oauthStateFilePath
            ?? Self.defaultRemoteOAuthStateFilePath(dataDir: savedConfig?.dataDir)
        {
            try? FileManager.default.removeItem(atPath: persistedPath)
        }

        guard wasAlive else {
            stop()
            return
        }

        guard wasRemoteMode else {
            remotePublicHost = nil
            return
        }

        // Terminate the remote-mode child process first so all in-memory OAuth tokens vanish immediately.
        stop()

        guard let config = savedConfig else {
            return
        }

        let preferredPort = previousBoundPort ?? config.port
        do {
            _ = try await startHttpServer(
                port: preferredPort,
                dataDir: config.dataDir,
                zeroAiConfigPath: config.zeroAiConfigPath,
                seedDemoTargets: config.seedDemoTargets,
                tokenFilePath: config.tokenFilePath,
                enableExtensions: config.enableExtensions,
                customToolsFilePath: config.customToolsFilePath,
                sessionBridgeFilePath: config.sessionBridgeFilePath,
                autoStartSessionBridge: config.autoStartSessionBridge,
                remotePublicHost: nil,
                startupTimeoutSeconds: config.startupTimeoutSeconds
            )
        } catch {
            guard preferredPort != 0 else {
                stop()
                return
            }
            // Retry on an ephemeral loopback port if the previous port is briefly unavailable.
            do {
                _ = try await startHttpServer(
                    port: 0,
                    dataDir: config.dataDir,
                    zeroAiConfigPath: config.zeroAiConfigPath,
                    seedDemoTargets: config.seedDemoTargets,
                    tokenFilePath: config.tokenFilePath,
                    enableExtensions: config.enableExtensions,
                    customToolsFilePath: config.customToolsFilePath,
                    sessionBridgeFilePath: config.sessionBridgeFilePath,
                    autoStartSessionBridge: config.autoStartSessionBridge,
                    remotePublicHost: nil,
                    startupTimeoutSeconds: config.startupTimeoutSeconds
                )
            } catch {
                stop()
            }
        }
    }

    /// Gracefully stops the `prism-mcp-server` child process and removes ephemeral files.
    public func stop() {
        lifecycleBox.terminateAndCleanup()
        if didStartOwnedSessionBridge {
            sessionBridgeServer.stop()
            didStartOwnedSessionBridge = false
        }
        isRunning = false
        boundAddress = nil
        tokenFilePath = nil
        serverPID = nil
        keychainSyncSucceeded = false
        extensionsEnabled = false
        remotePublicHost = nil
        sessionBridgeAddress = sessionBridgeServer.boundAddress
        if self === Self.shared {
            OraMcpClientManager.shared.clearBuiltInPrismBrowserMcp()
        }
    }

    /// Refreshes `isRunning` from the live process state (clearing metadata if the process exited).
    public func refreshProcessState() {
        let alive = lifecycleBox.isRunning
        if !alive && isRunning {
            stop()
        } else if isRunning != alive {
            isRunning = alive
        }
    }

    // MARK: - Strict Security Validators

    /// Enforces that `bindAddr` is strictly `127.0.0.1:<1...65535>`.
    public nonisolated static func isStrictLoopbackBindAddress(_ bindAddr: String) -> Bool {
        let parts = bindAddr.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[0] == "127.0.0.1",
              let port = UInt16(parts[1]),
              port > 0
        else {
            return false
        }
        return true
    }

    /// Verifies that the token file is a non-symlink regular file with POSIX mode `0600`
    /// and returns its non-empty token wrapped in `RedactedSecretValue`.
    public static func loadVerifiedToken(fromPath path: String) throws -> RedactedSecretValue {
        var st = stat()
        let statResult = path.withCString { Darwin.lstat($0, &st) }
        guard statResult == 0 else {
            throw LocalMcpServerError.tokenFileUnavailable(path)
        }

        let fileType = st.st_mode & S_IFMT
        guard fileType == S_IFREG else {
            throw LocalMcpServerError.insecureTokenFile(
                path: path,
                reason: "Token 檔必須為一般檔案（拒絕符號連結或特殊檔案）。"
            )
        }

        let permissions = st.st_mode & 0o777
        guard permissions == 0o600 else {
            let octal = String(permissions, radix: 8)
            throw LocalMcpServerError.insecureTokenFile(
                path: path,
                reason: "Token 檔權限必須嚴格為 0600，目前為 0\(octal)。"
            )
        }

        guard let data = FileManager.default.contents(atPath: path) else {
            throw LocalMcpServerError.tokenFileUnavailable(path)
        }

        let trimmed = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LocalMcpServerError.insecureTokenFile(
                path: path,
                reason: "Token 隔離檔內容不可為空。"
            )
        }

        return RedactedSecretValue(utf8String: trimmed)
    }
}
