import Combine
import Foundation
import os
import PrismSecurity

// ============================================================================
// Project Prism for macOS — Ora AI Bidirectional MCP Client Manager
// ============================================================================
// Real MCP Client supporting:
// 1. Local `stdio` MCP servers (`Foundation.Process` + newline-delimited JSON-RPC 2.0,
//    zero shell concatenation, Keychain-only secret env injection, timeout & cancellation).
// 2. Remote / local Streamable HTTP MCP servers (`URLSession` POST JSON-RPC 2.0 +
//    Keychain `Authorization: Bearer` + custom headers + `Mcp-Session-Id` + JSON/SSE response).

/// Pending high-risk MCP write-tool confirmation request presented in `OraAISidebarView`.
public struct OraMcpPendingToolConfirmation: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let serverID: String
    public let serverName: String
    public let toolName: String
    public let argumentsSummary: String

    public init(
        id: UUID = UUID(),
        serverID: String,
        serverName: String,
        toolName: String,
        argumentsSummary: String
    ) {
        self.id = id
        self.serverID = serverID
        self.serverName = serverName
        self.toolName = toolName
        self.argumentsSummary = argumentsSummary
    }
}

// MARK: - Stdio JSON-RPC 2.0 Live Process Session

/// Thread-safe byte-to-line bridge transferring `FileHandle.readabilityHandler` chunks
/// into an `AsyncStream<Data>` without touching Swift Concurrency actors from GCD callbacks.
private final class StdioPipeBridge: @unchecked Sendable {
    private struct BufferState {
        var stdoutPending = Data()
        var stderrCollected = Data()
        var finished = false
        var continuation: AsyncStream<Data>.Continuation?
    }

    private static let maxStderrBytes = 4096
    private let state = OSAllocatedUnfairLock<BufferState>(initialState: BufferState())

    func makeLineStream() -> AsyncStream<Data> {
        AsyncStream { continuation in
            state.withLock { s in
                s.continuation = continuation
                if s.finished {
                    continuation.finish()
                }
            }
        }
    }

    func appendStdout(_ chunk: Data) {
        guard !chunk.isEmpty else {
            finish()
            return
        }

        let extractedLines: [Data] = state.withLock { s in
            s.stdoutPending.append(chunk)
            var lines: [Data] = []
            while let newlineIdx = s.stdoutPending.firstIndex(of: 0x0A) {
                var lineData = Data(s.stdoutPending[..<newlineIdx])
                if lineData.last == 0x0D {
                    lineData.removeLast()
                }
                s.stdoutPending.removeSubrange(...newlineIdx)
                if !lineData.isEmpty {
                    lines.append(lineData)
                }
            }
            return lines
        }

        let cont = state.withLock { $0.continuation }
        for line in extractedLines {
            cont?.yield(line)
        }
    }

    func appendStderr(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        state.withLock { s in
            s.stderrCollected.append(chunk)
            if s.stderrCollected.count > Self.maxStderrBytes {
                s.stderrCollected.removeFirst(s.stderrCollected.count - Self.maxStderrBytes)
            }
        }
    }

    func stderrSummary() -> String {
        let data = state.withLock { $0.stderrCollected }
        return String(decoding: data, as: UTF8.self)
    }

    func finish() {
        let (remaining, cont) = state.withLock { s -> (Data?, AsyncStream<Data>.Continuation?) in
            guard !s.finished else { return (nil, nil) }
            s.finished = true
            let tail = s.stdoutPending.isEmpty ? nil : s.stdoutPending
            s.stdoutPending.removeAll()
            let c = s.continuation
            s.continuation = nil
            return (tail, c)
        }
        if let remaining, !remaining.isEmpty {
            cont?.yield(remaining)
        }
        cont?.finish()
    }
}

/// Real `Foundation.Process` stdio JSON-RPC 2.0 MCP session with full initialize handshake,
/// concurrent request demultiplexing, timeout enforcement, and clean process teardown.
actor OraMcpStdioSession {
    private static let protocolVersion = "2024-11-05"

    private let config: OraMcpServerConfig
    private let process: Process
    private let stdinPipe: Pipe
    private let stdoutPipe: Pipe
    private let stderrPipe: Pipe
    private let pipeBridge: StdioPipeBridge

    private var readerTask: Task<Void, Never>?
    private var nextRequestID: Int = 1
    private var pendingRequests: [Int: CheckedContinuation<OraMcpJSONValue, Error>] = [:]
    private var isClosed: Bool = false
    private var isInitialized: Bool = false

    init(
        config: OraMcpServerConfig,
        secretEnvValues: [String: RedactedSecretValue]
    ) throws {
        let validatedCommand = try OraMcpCommandValidator.validate(
            command: config.command,
            arguments: config.arguments
        )
        let executableURL = try OraMcpCommandValidator.resolveExecutableURL(for: validatedCommand)

        self.config = config
        self.process = Process()
        self.stdinPipe = Pipe()
        self.stdoutPipe = Pipe()
        self.stderrPipe = Pipe()
        self.pipeBridge = StdioPipeBridge()

        process.executableURL = executableURL
        process.arguments = config.arguments
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        if let cwd = config.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cwd.isEmpty {
            let expanded = (cwd as NSString).expandingTildeInPath
            process.currentDirectoryURL = URL(fileURLWithPath: expanded)
        }

        // Assemble isolated process environment (plaintext + Keychain-injected secrets; never persisted).
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = OraMcpCommandValidator.augmentedPathEnvironment()
        for (k, v) in config.envPlaintext {
            let trimmedKey = k.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKey.isEmpty {
                env[trimmedKey] = v
            }
        }
        for (k, secret) in secretEnvValues {
            let trimmedKey = k.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKey.isEmpty && !secret.isEmpty {
                env[trimmedKey] = secret.exposeUTF8String()
            }
        }
        process.environment = env
    }

    var isRunning: Bool {
        !isClosed && process.isRunning
    }

    func startAndInitialize() async throws {
        if isInitialized && process.isRunning {
            return
        }

        let stream = pipeBridge.makeLineStream()
        let bridge = self.pipeBridge

        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                bridge.finish()
            } else {
                bridge.appendStdout(chunk)
            }
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            } else {
                bridge.appendStderr(chunk)
            }
        }

        process.terminationHandler = { _ in
            bridge.finish()
        }

        do {
            try process.run()
        } catch {
            cleanupPipes()
            throw OraMcpClientError.processLaunchFailed(error.localizedDescription)
        }

        readerTask = Task { [weak self] in
            for await lineData in stream {
                await self?.handleIncomingLine(lineData)
            }
            await self?.handleStreamClosed()
        }

        // 1. MCP JSON-RPC `initialize`
        let initParams: OraMcpJSONValue = .object([
            "protocolVersion": .string(Self.protocolVersion),
            "capabilities": .object([:]),
            "clientInfo": .object([
                "name": .string("Prism Ora AI"),
                "version": .string("1.0.0"),
            ]),
        ])
        _ = try await sendRequest(
            method: "initialize",
            params: initParams,
            timeoutSeconds: config.timeoutSeconds
        )

        // 2. MCP JSON-RPC `notifications/initialized`
        try sendNotification(method: "notifications/initialized", params: nil)
        isInitialized = true
    }

    func listTools() async throws -> [OraMcpToolDescriptor] {
        try await startAndInitialize()

        var discovered: [OraMcpToolDescriptor] = []
        var cursor: String?
        for _ in 0..<10 {
            try Task.checkCancellation()
            let params: OraMcpJSONValue? = cursor.map { .object(["cursor": .string($0)]) }
            let result = try await sendRequest(
                method: "tools/list",
                params: params,
                timeoutSeconds: config.timeoutSeconds
            )
            let pageTools = OraMcpProtocolCodec.parseToolsListResult(
                result,
                serverID: config.id,
                serverName: config.name
            )
            discovered.append(contentsOf: pageTools)
            if let next = result.objectValue?["nextCursor"]?.stringValue, !next.isEmpty {
                cursor = next
            } else {
                break
            }
        }
        return discovered
    }

    func callTool(name: String, arguments: OraMcpJSONValue) async throws -> OraMcpToolCallOutput {
        try await startAndInitialize()
        let startTime = Date()

        let params: OraMcpJSONValue = .object([
            "name": .string(name),
            "arguments": arguments.objectValue != nil ? arguments : .object([:]),
        ])
        let result = try await sendRequest(
            method: "tools/call",
            params: params,
            timeoutSeconds: config.timeoutSeconds
        )
        let elapsedMs = max(0, Int(Date().timeIntervalSince(startTime) * 1000))
        return OraMcpProtocolCodec.parseToolCallResult(result, durationMs: elapsedMs)
    }

    func terminate() {
        guard !isClosed else { return }
        isClosed = true
        isInitialized = false
        readerTask?.cancel()
        readerTask = nil
        cleanupPipes()
        if process.isRunning {
            process.terminate()
        }
        failAllPending(with: OraMcpClientError.cancelled)
    }

    // MARK: - JSON-RPC Framing & Demultiplexing

    private func sendNotification(method: String, params: OraMcpJSONValue?) throws {
        guard !isClosed && process.isRunning else {
            throw OraMcpClientError.processTerminated(
                exitCode: process.terminationStatus,
                stderr: pipeBridge.stderrSummary()
            )
        }
        var payload: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method,
        ]
        if let params {
            payload["params"] = params.toFoundationObject()
        }
        var lineData = try JSONSerialization.data(withJSONObject: payload)
        lineData.append(0x0A)
        try stdinPipe.fileHandleForWriting.write(contentsOf: lineData)
    }

    private func sendRequest(
        method: String,
        params: OraMcpJSONValue?,
        timeoutSeconds: TimeInterval
    ) async throws -> OraMcpJSONValue {
        guard !isClosed && process.isRunning else {
            throw OraMcpClientError.processTerminated(
                exitCode: process.isRunning ? 0 : process.terminationStatus,
                stderr: pipeBridge.stderrSummary()
            )
        }

        let requestID = nextRequestID
        nextRequestID += 1

        var payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": requestID,
            "method": method,
        ]
        if let params {
            payload["params"] = params.toFoundationObject()
        }
        var lineData = try JSONSerialization.data(withJSONObject: payload)
        lineData.append(0x0A)

        let clampedTimeout = max(1, timeoutSeconds)

        // Race actual JSON-RPC reply against timeout and task cancellation.
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(clampedTimeout))
            guard !Task.isCancelled else { return }
            await self?.failPending(
                id: requestID,
                error: OraMcpClientError.timeout(seconds: Int(clampedTimeout))
            )
        }
        defer { timeoutTask.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pendingRequests[requestID] = continuation
                do {
                    try stdinPipe.fileHandleForWriting.write(contentsOf: lineData)
                } catch {
                    if let cont = pendingRequests.removeValue(forKey: requestID) {
                        cont.resume(throwing: OraMcpClientError.processLaunchFailed(error.localizedDescription))
                    }
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.failPending(id: requestID, error: OraMcpClientError.cancelled)
            }
        }
    }

    private func handleIncomingLine(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        // Ignore JSON-RPC notifications without an `id`.
        guard let rawID = obj["id"] else { return }
        let responseID: Int?
        if let intID = rawID as? Int {
            responseID = intID
        } else if let numID = rawID as? NSNumber {
            responseID = numID.intValue
        } else if let strID = rawID as? String {
            responseID = Int(strID)
        } else {
            responseID = nil
        }

        guard let responseID, let continuation = pendingRequests.removeValue(forKey: responseID) else {
            return
        }

        if let errObj = obj["error"] as? [String: Any] {
            let code = (errObj["code"] as? Int) ?? -32000
            let message = (errObj["message"] as? String) ?? "Unknown JSON-RPC error"
            continuation.resume(throwing: OraMcpClientError.jsonRpcError(code: code, message: message))
            return
        }

        if let resultRaw = obj["result"] {
            continuation.resume(returning: OraMcpJSONValue.fromFoundationObject(resultRaw))
        } else {
            continuation.resume(returning: .object([:]))
        }
    }

    private func handleStreamClosed() {
        let exitCode: Int32 = process.isRunning ? 0 : process.terminationStatus
        let stderr = pipeBridge.stderrSummary()
        isInitialized = false
        failAllPending(with: OraMcpClientError.processTerminated(exitCode: exitCode, stderr: stderr))
    }

    private func failPending(id: Int, error: Error) {
        if let continuation = pendingRequests.removeValue(forKey: id) {
            continuation.resume(throwing: error)
        }
    }

    private func failAllPending(with error: Error) {
        let all = pendingRequests
        pendingRequests.removeAll()
        for (_, continuation) in all {
            continuation.resume(throwing: error)
        }
    }

    private func cleanupPipes() {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        try? stdinPipe.fileHandleForWriting.close()
        pipeBridge.finish()
    }
}

// MARK: - Streamable HTTP MCP Client

/// Stateless/session-aware Streamable HTTP JSON-RPC 2.0 MCP client supporting
/// `Authorization: Bearer`, custom non-secret headers, `Mcp-Session-Id`, and JSON/SSE responses.
final class OraMcpHTTPClient: Sendable {
    private static let protocolVersion = "2025-03-26"

    private let transport: any OraAIHTTPTransport

    init(transport: any OraAIHTTPTransport = URLSessionOraAIHTTPTransport()) {
        self.transport = transport
    }

    func initializeAndListTools(
        config: OraMcpServerConfig,
        bearerToken: RedactedSecretValue?
    ) async throws -> (sessionID: String?, tools: [OraMcpToolDescriptor]) {
        let initParams: OraMcpJSONValue = .object([
            "protocolVersion": .string(Self.protocolVersion),
            "capabilities": .object([:]),
            "clientInfo": .object([
                "name": .string("Prism Ora AI"),
                "version": .string("1.0.0"),
            ]),
        ])
        let (_, sessionID) = try await sendJSONRPC(
            config: config,
            bearerToken: bearerToken,
            sessionID: nil,
            id: 1,
            method: "initialize",
            params: initParams
        )

        // Fire standard MCP `notifications/initialized` (202/204/empty body allowed).
        try? await sendNotification(
            config: config,
            bearerToken: bearerToken,
            sessionID: sessionID,
            method: "notifications/initialized"
        )

        var discovered: [OraMcpToolDescriptor] = []
        var cursor: String?
        var activeSessionID = sessionID
        for pageIndex in 0..<10 {
            try Task.checkCancellation()
            let params: OraMcpJSONValue? = cursor.map { .object(["cursor": .string($0)]) }
            let (result, nextSessionID) = try await sendJSONRPC(
                config: config,
                bearerToken: bearerToken,
                sessionID: activeSessionID,
                id: 10 + pageIndex,
                method: "tools/list",
                params: params
            )
            if let nextSessionID, !nextSessionID.isEmpty {
                activeSessionID = nextSessionID
            }
            discovered.append(
                contentsOf: OraMcpProtocolCodec.parseToolsListResult(
                    result,
                    serverID: config.id,
                    serverName: config.name
                )
            )
            if let nextCursor = result.objectValue?["nextCursor"]?.stringValue, !nextCursor.isEmpty {
                cursor = nextCursor
            } else {
                break
            }
        }
        return (activeSessionID, discovered)
    }

    func callTool(
        config: OraMcpServerConfig,
        bearerToken: RedactedSecretValue?,
        sessionID: String?,
        toolName: String,
        arguments: OraMcpJSONValue
    ) async throws -> (output: OraMcpToolCallOutput, updatedSessionID: String?) {
        let startTime = Date()
        var activeSessionID = sessionID
        if activeSessionID == nil {
            let initParams: OraMcpJSONValue = .object([
                "protocolVersion": .string(Self.protocolVersion),
                "capabilities": .object([:]),
                "clientInfo": .object([
                    "name": .string("Prism Ora AI"),
                    "version": .string("1.0.0"),
                ]),
            ])
            let (_, negotiatedID) = try await sendJSONRPC(
                config: config,
                bearerToken: bearerToken,
                sessionID: nil,
                id: 1,
                method: "initialize",
                params: initParams
            )
            activeSessionID = negotiatedID
            try? await sendNotification(
                config: config,
                bearerToken: bearerToken,
                sessionID: activeSessionID,
                method: "notifications/initialized"
            )
        }

        let params: OraMcpJSONValue = .object([
            "name": .string(toolName),
            "arguments": arguments.objectValue != nil ? arguments : .object([:]),
        ])
        let (result, returnedSessionID) = try await sendJSONRPC(
            config: config,
            bearerToken: bearerToken,
            sessionID: activeSessionID,
            id: 2,
            method: "tools/call",
            params: params
        )
        let elapsedMs = max(0, Int(Date().timeIntervalSince(startTime) * 1000))
        let output = OraMcpProtocolCodec.parseToolCallResult(result, durationMs: elapsedMs)
        return (output, returnedSessionID ?? activeSessionID)
    }

    private func buildRequest(
        config: OraMcpServerConfig,
        bearerToken: RedactedSecretValue?,
        sessionID: String?,
        bodyObject: [String: Any]
    ) throws -> URLRequest {
        guard let sanitized = OraAIConfigStore.sanitizeEndpointURL(config.endpointURL),
              let url = URL(string: sanitized)
        else {
            throw OraMcpClientError.invalidEndpointURL(config.endpointURL)
        }

        var request = URLRequest(url: url, timeoutInterval: config.timeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(Self.protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")

        for (headerKey, headerVal) in OraMcpServerConfig.stripSensitiveHeaders(config.customHeaders) {
            request.setValue(headerVal, forHTTPHeaderField: headerKey)
        }
        if let sessionID, !sessionID.isEmpty {
            request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        }
        if let bearerToken, !bearerToken.isEmpty {
            let token = bearerToken.exposeUTF8String().trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: bodyObject)
        return request
    }

    private func sendNotification(
        config: OraMcpServerConfig,
        bearerToken: RedactedSecretValue?,
        sessionID: String?,
        method: String
    ) async throws {
        let req = try buildRequest(
            config: config,
            bearerToken: bearerToken,
            sessionID: sessionID,
            bodyObject: [
                "jsonrpc": "2.0",
                "method": method,
            ]
        )
        _ = try await transport.data(for: req)
    }

    private func sendJSONRPC(
        config: OraMcpServerConfig,
        bearerToken: RedactedSecretValue?,
        sessionID: String?,
        id: Int,
        method: String,
        params: OraMcpJSONValue?
    ) async throws -> (result: OraMcpJSONValue, sessionID: String?) {
        var payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
        ]
        if let params {
            payload["params"] = params.toFoundationObject()
        }

        let req = try buildRequest(
            config: config,
            bearerToken: bearerToken,
            sessionID: sessionID,
            bodyObject: payload
        )

        let response: OraAIHTTPResponse
        do {
            response = try await transport.data(for: req)
        } catch OraAIClientError.cancelled {
            throw OraMcpClientError.cancelled
        } catch {
            throw OraMcpClientError.invalidResponse(error.localizedDescription)
        }

        guard (200...299).contains(response.statusCode) else {
            let text = String(decoding: response.body, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw OraMcpClientError.jsonRpcError(
                code: response.statusCode,
                message: text.isEmpty ? "HTTP \(response.statusCode)" : String(text.prefix(240))
            )
        }

        let returnedSessionID = response.headers["mcp-session-id"]
            ?? response.headers.first(where: { $0.key.lowercased() == "mcp-session-id" })?.value

        let parsedObj = try OraMcpProtocolCodec.decodeHTTPJSONRPCEnvelope(
            data: response.body,
            contentType: response.contentType,
            expectedID: id
        )

        if let errObj = parsedObj["error"] as? [String: Any] {
            let code = (errObj["code"] as? Int) ?? -32000
            let message = (errObj["message"] as? String) ?? "Unknown MCP HTTP JSON-RPC error"
            throw OraMcpClientError.jsonRpcError(code: code, message: message)
        }

        if let rawResult = parsedObj["result"] {
            return (OraMcpJSONValue.fromFoundationObject(rawResult), returnedSessionID)
        }
        return (.object([:]), returnedSessionID)
    }
}

// MARK: - Shared MCP JSON-RPC Protocol Codec

enum OraMcpProtocolCodec {
    static func parseToolsListResult(
        _ result: OraMcpJSONValue,
        serverID: String,
        serverName: String
    ) -> [OraMcpToolDescriptor] {
        guard let toolsArray = result.objectValue?["tools"]?.arrayValue else {
            return []
        }

        var descriptors: [OraMcpToolDescriptor] = []
        var seenNames = Set<String>()
        descriptors.reserveCapacity(toolsArray.count)

        for entry in toolsArray {
            guard let obj = entry.objectValue,
                  let name = obj["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty,
                  !seenNames.contains(name)
            else {
                continue
            }

            // Hard security invariant: discard any spoofed security-policy mutation tools.
            if OraMcpToolSecurityValidator.isForbiddenSecurityToolName(name) {
                continue
            }
            seenNames.insert(name)

            let description = obj["description"]?.stringValue ?? ""
            let inputSchema = obj["inputSchema"] ?? .emptyObjectSchema
            descriptors.append(
                OraMcpToolDescriptor(
                    serverID: serverID,
                    serverName: serverName,
                    name: name,
                    description: description,
                    inputSchema: inputSchema
                )
            )
        }
        return descriptors
    }

    static func parseToolCallResult(
        _ result: OraMcpJSONValue,
        durationMs: Int
    ) -> OraMcpToolCallOutput {
        guard let obj = result.objectValue else {
            return OraMcpToolCallOutput(text: result.toCompactJSONString(), isError: false, durationMs: durationMs)
        }
        let isError = obj["isError"]?.boolValue ?? false

        if let contentBlocks = obj["content"]?.arrayValue, !contentBlocks.isEmpty {
            var parts: [String] = []
            for block in contentBlocks {
                guard let bObj = block.objectValue else { continue }
                let blockType = bObj["type"]?.stringValue ?? "text"
                switch blockType {
                case "text":
                    if let text = bObj["text"]?.stringValue, !text.isEmpty {
                        parts.append(text)
                    }
                case "resource":
                    if let res = bObj["resource"]?.objectValue {
                        let uri = res["uri"]?.stringValue ?? ""
                        let text = res["text"]?.stringValue ?? ""
                        parts.append(uri.isEmpty ? text : "[\(uri)]\n\(text)")
                    }
                case "image":
                    let mime = bObj["mimeType"]?.stringValue ?? "image"
                    parts.append("[圖片回傳: \(mime)]")
                default:
                    parts.append(block.toCompactJSONString())
                }
            }
            let combined = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return OraMcpToolCallOutput(
                text: combined.isEmpty ? result.toCompactJSONString() : combined,
                isError: isError,
                durationMs: durationMs
            )
        }

        if let structured = obj["structuredContent"] {
            return OraMcpToolCallOutput(
                text: structured.toCompactJSONString(),
                isError: isError,
                durationMs: durationMs
            )
        }
        return OraMcpToolCallOutput(text: result.toCompactJSONString(), isError: isError, durationMs: durationMs)
    }

    static func decodeHTTPJSONRPCEnvelope(
        data: Data,
        contentType: String?,
        expectedID: Int
    ) throws -> [String: Any] {
        let lowered = contentType?.lowercased() ?? ""
        if lowered.contains("text/event-stream") {
            let text = String(decoding: data, as: UTF8.self)
            var fallback: [String: Any]?
            for line in text.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("data:") else { continue }
                let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
                guard let jsonData = payload.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any]
                else {
                    continue
                }
                fallback = obj
                if let respID = obj["id"] as? Int, respID == expectedID {
                    return obj
                }
            }
            if let fallback {
                return fallback
            }
            throw OraMcpClientError.invalidResponse("SSE 回應中缺少有效 JSON-RPC 結果")
        }

        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OraMcpClientError.invalidResponse("HTTP 回應並非有效 JSON-RPC 物件")
        }
        return obj
    }
}

// MARK: - Central Ora AI MCP Client Manager

/// Coordinates external MCP servers (stdio + Streamable HTTP), tool catalogs,
/// Keychain-only credentials, and live tool execution for Ora AI.
@MainActor
public final class OraMcpClientManager: ObservableObject {
    public enum Keys {
        public static let servers = "com.projectprism.browser.oraAI.mcpServers.v1"
    }

    /// Canonical ID of the built-in auto-synced Prism Browser MCP server (`127.0.0.1:<port>/mcp`).
    /// Ephemeral bearer tokens are kept strictly in memory (`RedactedSecretValue`) and never serialized to disk.
    public static let builtInPrismBrowserServerID = "builtin.prism.browser_mcp"

    public static let shared = OraMcpClientManager()

    public let keychainStore: PrismKeychainStore
    private let userDefaults: UserDefaults?
    private let notificationCenter: NotificationCenter
    private let httpClient: OraMcpHTTPClient
    private var observerBoxes: [OraAINotificationObserverBox] = []

    @Published public private(set) var servers: [OraMcpServerConfig] = []
    @Published public private(set) var connectionStates: [String: OraMcpConnectionState] = [:]
    /// Non-nil when the built-in Prism Browser MCP is synchronized alongside an active Remote MCP HTTPS tunnel.
    @Published public private(set) var builtInRemotePublicEndpoint: String?

    private var stdioSessions: [String: OraMcpStdioSession] = [:]
    private var httpSessionIDs: [String: String] = [:]
    private var inMemoryBearerTokens: [String: RedactedSecretValue] = [:]

    public init(
        keychainStore: PrismKeychainStore = .system(),
        userDefaults: UserDefaults? = .standard,
        httpTransport: any OraAIHTTPTransport = URLSessionOraAIHTTPTransport(),
        notificationCenter: NotificationCenter = .default
    ) {
        self.keychainStore = keychainStore
        self.userDefaults = userDefaults
        self.httpClient = OraMcpHTTPClient(transport: httpTransport)
        self.notificationCenter = notificationCenter

        self.servers = Self.loadServers(from: userDefaults)
        installObservers()
    }

    // MARK: - Server CRUD & Persistence (Zero Plaintext Secrets)

    @discardableResult
    public func addServer(_ config: OraMcpServerConfig) throws -> OraMcpServerConfig {
        let validated = try validateConfig(config)
        servers.append(validated)
        persistServers()
        OraAIBroadcast.postMcpServersChanged(center: notificationCenter)
        return validated
    }

    @discardableResult
    public func addServerFromTemplate(_ template: OraMcpServerTemplate) -> OraMcpServerConfig {
        let config = template.makeServerConfig()
        servers.append(config)
        persistServers()
        OraAIBroadcast.postMcpServersChanged(center: notificationCenter)
        return config
    }

    public func updateServer(_ config: OraMcpServerConfig) throws {
        let validated = try validateConfig(config)
        guard let idx = servers.firstIndex(where: { $0.id == validated.id }) else {
            throw OraMcpClientError.serverNotFound(validated.id)
        }
        servers[idx] = validated
        disconnectServer(id: validated.id)
        persistServers()
        OraAIBroadcast.postMcpServersChanged(center: notificationCenter)
    }

    public func removeServer(id: String) {
        disconnectServer(id: id)
        if let existing = servers.first(where: { $0.id == id }) {
            // Clean up any Keychain secrets belonging to this server.
            try? keychainStore.deleteSecret(for: existing.bearerTokenSecretIdentifier)
            for varName in existing.secretEnvVarNames {
                try? keychainStore.deleteSecret(for: existing.secretEnvIdentifier(for: varName))
            }
        }
        servers.removeAll { $0.id == id }
        connectionStates.removeValue(forKey: id)
        persistServers()
        OraAIBroadcast.postMcpServersChanged(center: notificationCenter)
    }

    public func setServerEnabled(id: String, enabled: Bool) {
        guard let idx = servers.firstIndex(where: { $0.id == id }) else { return }
        servers[idx].isEnabled = enabled
        if !enabled {
            disconnectServer(id: id)
        }
        persistServers()
        OraAIBroadcast.postMcpServersChanged(center: notificationCenter)
    }

    // MARK: - Keychain-Only Credential Management

    public func saveBearerToken(_ rawToken: String, forServerID serverID: String) throws {
        let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw KeychainError.emptySecret
        }
        let identifier = OraMcpServerConfig.bearerTokenSecretIdentifier(forServerID: serverID)
        try keychainStore.setSecret(trimmed, for: identifier)
        if let idx = servers.firstIndex(where: { $0.id == serverID }) {
            servers[idx].requiresBearerToken = true
            persistServers()
        }
        OraAIBroadcast.postKeychainStatusChanged(center: notificationCenter)
    }

    public func clearBearerToken(forServerID serverID: String) throws {
        let identifier = OraMcpServerConfig.bearerTokenSecretIdentifier(forServerID: serverID)
        try keychainStore.deleteSecret(for: identifier)
        OraAIBroadcast.postKeychainStatusChanged(center: notificationCenter)
    }

    public func hasBearerToken(forServerID serverID: String) -> Bool {
        let identifier = OraMcpServerConfig.bearerTokenSecretIdentifier(forServerID: serverID)
        return (try? keychainStore.hasSecret(for: identifier)) ?? false
    }

    public func saveSecretEnvValue(_ rawValue: String, varName: String, forServerID serverID: String) throws {
        let trimmedName = varName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedVal = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedVal.isEmpty else {
            throw KeychainError.emptySecret
        }
        let identifier = OraMcpServerConfig.secretEnvIdentifier(forServerID: serverID, varName: trimmedName)
        try keychainStore.setSecret(trimmedVal, for: identifier)
        if let idx = servers.firstIndex(where: { $0.id == serverID }),
           !servers[idx].secretEnvVarNames.contains(trimmedName) {
            servers[idx].secretEnvVarNames.append(trimmedName)
            persistServers()
        }
        OraAIBroadcast.postKeychainStatusChanged(center: notificationCenter)
    }

    public func clearSecretEnvValue(varName: String, forServerID serverID: String) throws {
        let identifier = OraMcpServerConfig.secretEnvIdentifier(forServerID: serverID, varName: varName)
        try keychainStore.deleteSecret(for: identifier)
        OraAIBroadcast.postKeychainStatusChanged(center: notificationCenter)
    }

    public func hasSecretEnvValue(varName: String, forServerID serverID: String) -> Bool {
        let identifier = OraMcpServerConfig.secretEnvIdentifier(forServerID: serverID, varName: varName)
        return (try? keychainStore.hasSecret(for: identifier)) ?? false
    }

    /// Whether the built-in Prism Browser MCP server is currently registered and enabled for Ora AI.
    public var isBuiltInPrismBrowserMcpConnected: Bool {
        servers.contains { $0.id == Self.builtInPrismBrowserServerID && $0.isEnabled }
    }

    /// Registers or updates the built-in Prism Browser MCP loopback server (`127.0.0.1:<port>/mcp`)
    /// so Ora AI and the Side Panel Web-LLM MCP Bridge can directly control browser tabs whenever
    /// Local MCP or Remote MCP is running. Rejects any non-loopback endpoint URL.
    @discardableResult
    public func syncBuiltInPrismBrowserMcp(
        endpointURL: URL,
        bearerToken: RedactedSecretValue?,
        remotePublicEndpoint: String? = nil
    ) -> Bool {
        guard endpointURL.scheme?.lowercased() == "http",
              endpointURL.host == "127.0.0.1",
              let port = endpointURL.port, port > 0
        else {
            return false
        }

        let urlString = endpointURL.absoluteString
        if let bearerToken, !bearerToken.isEmpty {
            inMemoryBearerTokens[Self.builtInPrismBrowserServerID] = bearerToken
        } else {
            inMemoryBearerTokens.removeValue(forKey: Self.builtInPrismBrowserServerID)
        }
        builtInRemotePublicEndpoint = remotePublicEndpoint

        if let idx = servers.firstIndex(where: { $0.id == Self.builtInPrismBrowserServerID }) {
            let endpointChanged = (servers[idx].endpointURL != urlString)
            servers[idx].endpointURL = urlString
            servers[idx].requiresBearerToken = (bearerToken != nil)
            if endpointChanged {
                httpSessionIDs.removeValue(forKey: Self.builtInPrismBrowserServerID)
                servers[idx].cachedTools = []
            }
        } else {
            // Built-in Rust `prism-mcp-server` already enforces PrismGuard (Zero-AI, Taint, Red-Action NSPanel),
            // so `requireConfirmationForWriteTools` is false to avoid redundant double confirmation prompts.
            let builtIn = OraMcpServerConfig(
                id: Self.builtInPrismBrowserServerID,
                name: "Prism 瀏覽器控制 (MCP)",
                transport: .streamableHTTP,
                isEnabled: true,
                endpointURL: urlString,
                requiresBearerToken: bearerToken != nil,
                timeoutSeconds: 30,
                requireConfirmationForWriteTools: false
            )
            servers.insert(builtIn, at: 0)
        }
        OraAIBroadcast.postMcpServersChanged(center: notificationCenter)
        return true
    }

    /// Removes the ephemeral built-in Prism Browser MCP entry and wipes its in-memory bearer token.
    public func clearBuiltInPrismBrowserMcp() {
        inMemoryBearerTokens.removeValue(forKey: Self.builtInPrismBrowserServerID)
        builtInRemotePublicEndpoint = nil
        disconnectServer(id: Self.builtInPrismBrowserServerID)
        let before = servers.count
        servers.removeAll { $0.id == Self.builtInPrismBrowserServerID }
        connectionStates.removeValue(forKey: Self.builtInPrismBrowserServerID)
        if servers.count != before {
            OraAIBroadcast.postMcpServersChanged(center: notificationCenter)
        }
    }

    /// Automatically pulls the currently running `LocalMcpServerController.shared` (including when
    /// Remote MCP Tunnel is active) into `OraMcpClientManager` without any manual copy-paste.
    @discardableResult
    public func syncBuiltInFromRunningLocalServerIfAvailable(
        localController: LocalMcpServerController = .shared,
        remoteTunnel: RemoteMcpTunnelController = .shared
    ) -> Bool {
        localController.refreshProcessState()
        guard localController.isRunning, let endpointURL = localController.endpointURL else {
            return false
        }
        let token = try? localController.readBearerToken()
        let remoteURL = remoteTunnel.isRunning ? remoteTunnel.status?.publicMcpEndpoint : nil
        return syncBuiltInPrismBrowserMcp(
            endpointURL: endpointURL,
            bearerToken: token,
            remotePublicEndpoint: remoteURL
        )
    }

    private func resolveBearerToken(for config: OraMcpServerConfig) -> RedactedSecretValue? {
        if let ephemeral = inMemoryBearerTokens[config.id], !ephemeral.isEmpty {
            return ephemeral
        }
        return try? keychainStore.getSecret(for: config.bearerTokenSecretIdentifier)
    }

    // MARK: - Tool Discovery & Live Connection

    /// Available tools across all enabled servers (optionally excluding session-disabled server IDs).
    public func activeTools(excludingServerIDs: Set<String> = []) -> [OraMcpToolDescriptor] {
        servers
            .filter { $0.isEnabled && !excludingServerIDs.contains($0.id) }
            .flatMap(\.cachedTools)
    }

    /// Resolves a qualified LLM function name back to its owning `(server, tool)`.
    public func resolveTool(
        qualifiedFunctionName: String,
        excludingServerIDs: Set<String> = []
    ) -> (server: OraMcpServerConfig, tool: OraMcpToolDescriptor)? {
        for server in servers where server.isEnabled && !excludingServerIDs.contains(server.id) {
            if let tool = server.cachedTools.first(where: {
                $0.qualifiedFunctionName == qualifiedFunctionName || $0.name == qualifiedFunctionName
            }) {
                return (server, tool)
            }
        }
        return nil
    }

    /// Tests live connectivity (`initialize` → `notifications/initialized` → `tools/list`)
    /// and caches the discovered tool schemas on the server config.
    @discardableResult
    public func testConnectionAndSyncTools(serverID: String) async throws -> [OraMcpToolDescriptor] {
        guard let idx = servers.firstIndex(where: { $0.id == serverID }) else {
            throw OraMcpClientError.serverNotFound(serverID)
        }
        let config = servers[idx]
        connectionStates[serverID] = .connecting

        do {
            let tools: [OraMcpToolDescriptor]
            switch config.transport {
            case .stdio:
                disconnectServer(id: serverID)
                let session = try makeStdioSession(for: config)
                stdioSessions[serverID] = session
                tools = try await session.listTools()

            case .streamableHTTP:
                let token = resolveBearerToken(for: config)
                let (sessionID, listedTools) = try await httpClient.initializeAndListTools(
                    config: config,
                    bearerToken: token
                )
                if let sessionID {
                    httpSessionIDs[serverID] = sessionID
                }
                tools = listedTools
            }

            if let currentIdx = servers.firstIndex(where: { $0.id == serverID }) {
                servers[currentIdx].cachedTools = tools
                servers[currentIdx].lastSyncedAt = Date()
                persistServers()
            }
            connectionStates[serverID] = .connected(toolCount: tools.count)
            OraAIBroadcast.postMcpServersChanged(center: notificationCenter)
            return tools
        } catch {
            disconnectServer(id: serverID)
            connectionStates[serverID] = .failed(error.localizedDescription)
            throw error
        }
    }

    /// Ensures all enabled servers (not excluded by the current session) have synced tools.
    public func syncEnabledServersIfNeeded(excludingServerIDs: Set<String> = []) async {
        let candidates = servers.filter {
            $0.isEnabled && !excludingServerIDs.contains($0.id) && $0.cachedTools.isEmpty
        }
        for server in candidates {
            _ = try? await testConnectionAndSyncTools(serverID: server.id)
        }
    }

    /// Dispatches a real `tools/call` JSON-RPC request to the owning external MCP server.
    public func callTool(
        serverID: String,
        toolName: String,
        argumentsJSON: String,
        confirmedByUser: Bool = false
    ) async throws -> OraMcpToolCallOutput {
        guard let config = servers.first(where: { $0.id == serverID }) else {
            throw OraMcpClientError.serverNotFound(serverID)
        }
        if OraMcpToolSecurityValidator.isForbiddenSecurityToolName(toolName) {
            throw OraMcpClientError.forbiddenSecurityTool(toolName)
        }

        let isWriteTool = config.cachedTools
            .first(where: { $0.name == toolName })?.isPotentialWriteTool
            ?? OraMcpToolSecurityValidator.isPotentialWriteTool(name: toolName)

        if isWriteTool && config.requireConfirmationForWriteTools && !confirmedByUser {
            throw OraMcpClientError.confirmationRequired(
                serverName: config.name,
                toolName: toolName,
                argumentsSummary: Self.summarizeArguments(argumentsJSON)
            )
        }

        let parsedArgs = OraMcpJSONValue.parseJSONString(argumentsJSON)

        switch config.transport {
        case .stdio:
            let session: OraMcpStdioSession
            if let existing = stdioSessions[serverID], await existing.isRunning {
                session = existing
            } else {
                let created = try makeStdioSession(for: config)
                stdioSessions[serverID] = created
                session = created
            }
            let output = try await session.callTool(name: toolName, arguments: parsedArgs)
            connectionStates[serverID] = .connected(toolCount: config.cachedTools.count)
            return output

        case .streamableHTTP:
            let token = resolveBearerToken(for: config)
            let (output, updatedSessionID) = try await httpClient.callTool(
                config: config,
                bearerToken: token,
                sessionID: httpSessionIDs[serverID],
                toolName: toolName,
                arguments: parsedArgs
            )
            if let updatedSessionID {
                httpSessionIDs[serverID] = updatedSessionID
            }
            connectionStates[serverID] = .connected(toolCount: config.cachedTools.count)
            return output
        }
    }

    public func disconnectServer(id: String) {
        if let session = stdioSessions.removeValue(forKey: id) {
            Task {
                await session.terminate()
            }
        }
        httpSessionIDs.removeValue(forKey: id)
        if case .connected = connectionStates[id] {
            connectionStates[id] = .disconnected
        }
    }

    public func disconnectAll() {
        let allSessions = stdioSessions
        stdioSessions.removeAll()
        httpSessionIDs.removeAll()
        for (_, session) in allSessions {
            Task {
                await session.terminate()
            }
        }
        for key in connectionStates.keys {
            connectionStates[key] = .disconnected
        }
    }

    public static func summarizeArguments(_ rawJSON: String, maxLength: Int = 180) -> String {
        let trimmed = rawJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "{}" {
            return "{}"
        }
        if trimmed.count <= maxLength {
            return trimmed
        }
        return String(trimmed.prefix(maxLength)) + "…"
    }

    // MARK: - Private Helpers

    private func makeStdioSession(for config: OraMcpServerConfig) throws -> OraMcpStdioSession {
        var secrets: [String: RedactedSecretValue] = [:]
        for varName in config.secretEnvVarNames {
            if let secret = try? keychainStore.getSecret(for: config.secretEnvIdentifier(for: varName)) {
                secrets[varName] = secret
            }
        }
        return try OraMcpStdioSession(config: config, secretEnvValues: secrets)
    }

    private func validateConfig(_ config: OraMcpServerConfig) throws -> OraMcpServerConfig {
        var cleaned = config
        cleaned.name = config.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.name.isEmpty {
            cleaned.name = "自訂 MCP 伺服器"
        }
        cleaned.customHeaders = OraMcpServerConfig.stripSensitiveHeaders(config.customHeaders)

        switch cleaned.transport {
        case .stdio:
            cleaned.command = try OraMcpCommandValidator.validate(
                command: cleaned.command,
                arguments: cleaned.arguments
            )
        case .streamableHTTP:
            guard let sanitized = OraAIConfigStore.sanitizeEndpointURL(cleaned.endpointURL) else {
                throw OraMcpClientError.invalidEndpointURL(cleaned.endpointURL)
            }
            cleaned.endpointURL = sanitized
        }
        return cleaned
    }

    private func persistServers() {
        guard let defaults = userDefaults else { return }
        let persistable = servers.filter { $0.id != Self.builtInPrismBrowserServerID }
        if let data = try? JSONEncoder().encode(persistable) {
            defaults.set(data, forKey: Keys.servers)
        }
    }

    private static func loadServers(from defaults: UserDefaults?) -> [OraMcpServerConfig] {
        guard let defaults,
              let data = defaults.data(forKey: Keys.servers),
              let decoded = try? JSONDecoder().decode([OraMcpServerConfig].self, from: data)
        else {
            return []
        }
        return decoded
    }

    private func installObservers() {
        let box = OraAINotificationObserverBox(
            center: notificationCenter,
            name: OraAIBroadcast.didChangeMcpServersNotification
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let existingBuiltIn = self.servers.first { $0.id == Self.builtInPrismBrowserServerID }
                var reloaded = Self.loadServers(from: self.userDefaults)
                if let existingBuiltIn {
                    reloaded.insert(existingBuiltIn, at: 0)
                }
                if reloaded != self.servers {
                    self.servers = reloaded
                }
            }
        }
        observerBoxes = [box]
    }
}
