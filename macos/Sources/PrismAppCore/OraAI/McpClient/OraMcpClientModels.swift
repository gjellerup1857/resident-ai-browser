import CoreFoundation
import Foundation
import PrismSecurity

// ============================================================================
// Project Prism for macOS — Ora AI Bidirectional MCP Client Domain Models
// ============================================================================
// Pure Swift 6 `Sendable` / `Codable` domain types for external MCP servers,
// JSON-RPC 2.0 tool descriptors, templates, command injection guards, and
// Keychain-only credential identifiers.
//
// Security invariants:
// - NEVER persist Bearer tokens or secret environment values in JSON / UserDefaults.
// - All secrets use `SecretKeyIdentifier.customProvider(...)` inside `PrismKeychainStore`.
// - Reject shell wrappers & shell metacharacters in stdio commands (zero `/bin/sh -c`).
// - Hard-block any external tool attempting to spoof security-policy mutation tools.

/// Transport protocol used by an external MCP server connected to Ora AI.
public enum OraMcpTransportKind: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case stdio = "stdio"
    case streamableHTTP = "streamable_http"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .stdio:
            return "本機程序 (stdio)"
        case .streamableHTTP:
            return "Streamable HTTP"
        }
    }

    public var shortBadge: String {
        switch self {
        case .stdio:
            return "stdio"
        case .streamableHTTP:
            return "HTTP"
        }
    }
}

/// Strictly `Sendable` and `Codable` representation of arbitrary JSON values used in
/// MCP tool input schemas, JSON-RPC 2.0 payloads, and tool call arguments.
public enum OraMcpJSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([OraMcpJSONValue])
    case object([String: OraMcpJSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
        } else if let intVal = try? container.decode(Int.self) {
            self = .int(intVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self = .double(doubleVal)
        } else if let strVal = try? container.decode(String.self) {
            self = .string(strVal)
        } else if let arrVal = try? container.decode([OraMcpJSONValue].self) {
            self = .array(arrVal)
        } else if let objVal = try? container.decode([String: OraMcpJSONValue].self) {
            self = .object(objVal)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value in OraMcpJSONValue"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    /// Converts this `Sendable` JSON tree into a Foundation object compatible with `JSONSerialization`.
    public func toFoundationObject() -> Any {
        switch self {
        case .null:
            return NSNull()
        case .bool(let value):
            return value
        case .int(let value):
            return value
        case .double(let value):
            return value
        case .string(let value):
            return value
        case .array(let items):
            return items.map { $0.toFoundationObject() }
        case .object(let dict):
            var result: [String: Any] = [:]
            result.reserveCapacity(dict.count)
            for (k, v) in dict {
                result[k] = v.toFoundationObject()
            }
            return result
        }
    }

    /// Parses a Foundation JSON object returned by `JSONSerialization` into `OraMcpJSONValue`.
    public static func fromFoundationObject(_ raw: Any) -> OraMcpJSONValue {
        if raw is NSNull {
            return .null
        }
        if let num = raw as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            let dbl = num.doubleValue
            if dbl.isFinite, dbl == floor(dbl), dbl >= Double(Int.min), dbl <= Double(Int.max) {
                return .int(num.intValue)
            }
            return .double(dbl)
        }
        if let str = raw as? String {
            return .string(str)
        }
        if let arr = raw as? [Any] {
            return .array(arr.map { fromFoundationObject($0) })
        }
        if let dict = raw as? [String: Any] {
            var mapped: [String: OraMcpJSONValue] = [:]
            mapped.reserveCapacity(dict.count)
            for (k, v) in dict {
                mapped[k] = fromFoundationObject(v)
            }
            return .object(mapped)
        }
        return .string(String(describing: raw))
    }

    /// Parses a UTF-8 JSON string into `OraMcpJSONValue` (returns `.object([:])` if blank).
    public static func parseJSONString(_ raw: String) -> OraMcpJSONValue {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data)
        else {
            return .object([:])
        }
        return fromFoundationObject(obj)
    }

    /// Serializes this value into a compact UTF-8 JSON string.
    public func toCompactJSONString() -> String {
        let foundation = toFoundationObject()
        guard JSONSerialization.isValidJSONObject(foundation),
              let data = try? JSONSerialization.data(withJSONObject: foundation, options: [.sortedKeys])
        else {
            switch self {
            case .string(let s):
                return s
            case .int(let i):
                return String(i)
            case .double(let d):
                return String(d)
            case .bool(let b):
                return b ? "true" : "false"
            case .null:
                return "null"
            case .array, .object:
                return "{}"
            }
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Returns a Gemini-compatible schema object stripping keywords rejected by Google Gemini
    /// `functionDeclarations` (`$schema`, `additionalProperties`, `default`, `title`, `$defs`, `definitions`).
    public func sanitizedForGeminiSchema() -> OraMcpJSONValue {
        switch self {
        case .object(let dict):
            let forbiddenKeys: Set<String> = [
                "$schema",
                "$id",
                "$defs",
                "definitions",
                "additionalProperties",
                "default",
                "examples",
                "title",
                "exclusiveMinimum",
                "exclusiveMaximum",
                "minLength",
                "maxLength",
                "pattern",
                "format",
            ]
            var cleaned: [String: OraMcpJSONValue] = [:]
            for (k, v) in dict where !forbiddenKeys.contains(k) {
                cleaned[k] = v.sanitizedForGeminiSchema()
            }
            if cleaned["type"] == nil && cleaned["properties"] != nil {
                cleaned["type"] = .string("object")
            }
            return .object(cleaned)
        case .array(let items):
            return .array(items.map { $0.sanitizedForGeminiSchema() })
        default:
            return self
        }
    }

    public var objectValue: [String: OraMcpJSONValue]? {
        if case .object(let dict) = self { return dict }
        return nil
    }

    public var arrayValue: [OraMcpJSONValue]? {
        if case .array(let arr) = self { return arr }
        return nil
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var intValue: Int? {
        if case .int(let i) = self { return i }
        return nil
    }

    public static let emptyObjectSchema: OraMcpJSONValue = .object([
        "type": .string("object"),
        "properties": .object([:]),
    ])
}

/// Descriptor for a single tool discovered from an external MCP server via `tools/list`.
public struct OraMcpToolDescriptor: Identifiable, Codable, Hashable, Sendable {
    public let serverID: String
    public let serverName: String
    public let name: String
    public let description: String
    public let inputSchema: OraMcpJSONValue
    public let isPotentialWriteTool: Bool

    public var id: String { "\(serverID)::\(name)" }

    public init(
        serverID: String,
        serverName: String,
        name: String,
        description: String,
        inputSchema: OraMcpJSONValue = .emptyObjectSchema,
        isPotentialWriteTool: Bool? = nil
    ) {
        self.serverID = serverID
        self.serverName = serverName
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.isPotentialWriteTool = isPotentialWriteTool ?? OraMcpToolSecurityValidator.isPotentialWriteTool(name: name)
    }

    /// Deterministic function name matching OpenAI/Anthropic/Gemini `^[a-zA-Z0-9_-]{1,64}$`.
    public var qualifiedFunctionName: String {
        Self.makeQualifiedFunctionName(serverID: serverID, toolName: name)
    }

    public static func makeQualifiedFunctionName(serverID: String, toolName: String) -> String {
        let serverPart = sanitizeIdentifierSegment(serverID, maxLength: 16)
        let toolPart = sanitizeIdentifierSegment(toolName, maxLength: 32)
        let hash = stableShortHash("\(serverID)::\(toolName)")
        let raw = "mcp_\(serverPart)_\(toolPart)_\(hash)"
        return String(raw.prefix(64))
    }

    private static func sanitizeIdentifierSegment(_ raw: String, maxLength: Int) -> String {
        var result = ""
        result.reserveCapacity(min(raw.count, maxLength))
        for scalar in raw.unicodeScalars {
            let isAllowed = (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
                || (scalar.value >= 48 && scalar.value <= 57)
                || scalar == "_"
                || scalar == "-"
            result.append(isAllowed ? Character(scalar) : "_")
            if result.count >= maxLength { break }
        }
        return result.isEmpty ? "tool" : result
    }

    private static func stableShortHash(_ input: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in input.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return String(format: "%06llx", hash & 0xFF_FFFF)
    }
}

/// Non-secret persisted configuration for a single external MCP server.
///
/// Security guarantee:
/// - Bearer tokens and secret environment variable values are NEVER stored in this struct;
///   only key names (`secretEnvVarNames`, `requiresBearerToken`) are recorded here while the
///   actual values live exclusively in `PrismKeychainStore`.
public struct OraMcpServerConfig: Identifiable, Codable, Hashable, Sendable {
    public static let defaultTimeoutSeconds: TimeInterval = 25
    public static let minTimeoutSeconds: TimeInterval = 3
    public static let maxTimeoutSeconds: TimeInterval = 120

    public let id: String
    public var name: String
    public var transport: OraMcpTransportKind
    public var isEnabled: Bool

    // Stdio configuration (zero shell concatenation — executed via `Process.executableURL` + `arguments`)
    public var command: String
    public var arguments: [String]
    public var workingDirectory: String?
    /// Strictly non-secret environment variables (e.g., `OBSIDIAN_VAULT_PATH`).
    public var envPlaintext: [String: String]
    /// Names of secret environment variables whose values are loaded from macOS Keychain at launch.
    public var secretEnvVarNames: [String]

    // Streamable HTTP configuration
    public var endpointURL: String
    /// Non-secret custom headers (never `Authorization`).
    public var customHeaders: [String: String]
    public var requiresBearerToken: Bool

    // Behavior & cache
    public var timeoutSeconds: TimeInterval
    public var requireConfirmationForWriteTools: Bool
    public var cachedTools: [OraMcpToolDescriptor]
    public var lastSyncedAt: Date?
    public var templateID: String?

    public init(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        transport: OraMcpTransportKind,
        isEnabled: Bool = true,
        command: String = "",
        arguments: [String] = [],
        workingDirectory: String? = nil,
        envPlaintext: [String: String] = [:],
        secretEnvVarNames: [String] = [],
        endpointURL: String = "",
        customHeaders: [String: String] = [:],
        requiresBearerToken: Bool = false,
        timeoutSeconds: TimeInterval = OraMcpServerConfig.defaultTimeoutSeconds,
        requireConfirmationForWriteTools: Bool = true,
        cachedTools: [OraMcpToolDescriptor] = [],
        lastSyncedAt: Date? = nil,
        templateID: String? = nil
    ) {
        self.id = id
        self.name = name
        self.transport = transport
        self.isEnabled = isEnabled
        self.command = command
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.envPlaintext = envPlaintext
        self.secretEnvVarNames = secretEnvVarNames
        self.endpointURL = endpointURL
        self.customHeaders = Self.stripSensitiveHeaders(customHeaders)
        self.requiresBearerToken = requiresBearerToken
        self.timeoutSeconds = min(max(timeoutSeconds, Self.minTimeoutSeconds), Self.maxTimeoutSeconds)
        self.requireConfirmationForWriteTools = requireConfirmationForWriteTools
        self.cachedTools = cachedTools
        self.lastSyncedAt = lastSyncedAt
        self.templateID = templateID
    }

    /// Canonical Keychain identifier for this server's Streamable HTTP Bearer Token.
    public var bearerTokenSecretIdentifier: SecretKeyIdentifier {
        Self.bearerTokenSecretIdentifier(forServerID: id)
    }

    public static func bearerTokenSecretIdentifier(forServerID serverID: String) -> SecretKeyIdentifier {
        .customProvider("ora_mcp_bearer_\(serverID)")
    }

    /// Canonical Keychain identifier for a secret environment variable belonging to this server.
    public func secretEnvIdentifier(for varName: String) -> SecretKeyIdentifier {
        Self.secretEnvIdentifier(forServerID: id, varName: varName)
    }

    public static func secretEnvIdentifier(forServerID serverID: String, varName: String) -> SecretKeyIdentifier {
        .customProvider("ora_mcp_env_\(serverID)_\(varName)")
    }

    /// Strips sensitive headers (`Authorization`, `Cookie`, `X-Api-Key`) so they can never be stored plaintext.
    public static func stripSensitiveHeaders(_ headers: [String: String]) -> [String: String] {
        let blocked: Set<String> = ["authorization", "proxy-authorization", "cookie", "x-api-key"]
        var safe: [String: String] = [:]
        for (key, value) in headers {
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty, !blocked.contains(trimmedKey.lowercased()) else { continue }
            safe[trimmedKey] = value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return safe
    }
}

/// Built-in one-click MCP server templates matching the Project Prism AI & MCP Blueprint.
public struct OraMcpServerTemplate: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let subtitle: String
    public let symbolName: String
    public let transport: OraMcpTransportKind
    public let command: String
    public let arguments: [String]
    public let endpointURL: String
    public let defaultSecretEnvVarNames: [String]
    public let defaultEnvPlaintext: [String: String]
    public let requiresBearerToken: Bool

    public func makeServerConfig() -> OraMcpServerConfig {
        OraMcpServerConfig(
            id: "\(id)-\(UUID().uuidString.prefix(8).lowercased())",
            name: name,
            transport: transport,
            isEnabled: true,
            command: command,
            arguments: arguments,
            envPlaintext: defaultEnvPlaintext,
            secretEnvVarNames: defaultSecretEnvVarNames,
            endpointURL: endpointURL,
            requiresBearerToken: requiresBearerToken,
            requireConfirmationForWriteTools: true,
            templateID: id
        )
    }

    public static let builtInTemplates: [OraMcpServerTemplate] = [
        OraMcpServerTemplate(
            id: "notion",
            name: "Notion",
            subtitle: "搜尋、閱讀與寫入 Notion 頁面與資料庫",
            symbolName: "doc.text",
            transport: .stdio,
            command: "npx",
            arguments: ["-y", "@notionhq/notion-mcp-server"],
            endpointURL: "",
            defaultSecretEnvVarNames: ["NOTION_TOKEN"],
            defaultEnvPlaintext: [:],
            requiresBearerToken: false
        ),
        OraMcpServerTemplate(
            id: "obsidian",
            name: "Obsidian",
            subtitle: "將網頁重點直接存入本機 Obsidian 知識庫",
            symbolName: "book.closed",
            transport: .stdio,
            command: "npx",
            arguments: ["-y", "mcp-obsidian", NSHomeDirectory() + "/Documents/Obsidian"],
            endpointURL: "",
            defaultSecretEnvVarNames: [],
            defaultEnvPlaintext: [:],
            requiresBearerToken: false
        ),
        OraMcpServerTemplate(
            id: "github",
            name: "GitHub",
            subtitle: "查詢 Repo、程式碼並直接建立或留言 Issue / PR",
            symbolName: "chevron.left.forwardslash.chevron.right",
            transport: .stdio,
            command: "npx",
            arguments: ["-y", "@modelcontextprotocol/server-github"],
            endpointURL: "",
            defaultSecretEnvVarNames: ["GITHUB_PERSONAL_ACCESS_TOKEN"],
            defaultEnvPlaintext: [:],
            requiresBearerToken: false
        ),
        OraMcpServerTemplate(
            id: "linear",
            name: "Linear",
            subtitle: "管理 Linear Issues、專案與週期",
            symbolName: "checklist",
            transport: .streamableHTTP,
            command: "",
            arguments: [],
            endpointURL: "https://mcp.linear.app/mcp",
            defaultSecretEnvVarNames: [],
            defaultEnvPlaintext: [:],
            requiresBearerToken: true
        ),
        OraMcpServerTemplate(
            id: "google-calendar",
            name: "Google Calendar",
            subtitle: "查詢行事曆行程與建立會議事件",
            symbolName: "calendar",
            transport: .stdio,
            command: "npx",
            arguments: ["-y", "@cocal/google-calendar-mcp"],
            endpointURL: "",
            defaultSecretEnvVarNames: ["GOOGLE_OAUTH_CREDENTIALS"],
            defaultEnvPlaintext: [:],
            requiresBearerToken: false
        ),
        OraMcpServerTemplate(
            id: "filesystem",
            name: "本機檔案系統",
            subtitle: "安全讀寫指定本機資料夾內的檔案",
            symbolName: "folder",
            transport: .stdio,
            command: "npx",
            arguments: ["-y", "@modelcontextprotocol/server-filesystem", NSHomeDirectory() + "/Documents"],
            endpointURL: "",
            defaultSecretEnvVarNames: [],
            defaultEnvPlaintext: [:],
            requiresBearerToken: false
        ),
    ]
}

/// Live connection state of an external MCP server.
public enum OraMcpConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected(toolCount: Int)
    case failed(String)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var statusLabel: String {
        switch self {
        case .disconnected:
            return "未連線"
        case .connecting:
            return "連線中…"
        case .connected(let count):
            return "已連線 · \(count) 個工具"
        case .failed:
            return "連線失敗"
        }
    }
}

/// Execution lifecycle status of a single MCP tool call rendered inside Ora AI chat.
public enum OraAIToolExecutionStatus: String, Codable, Hashable, Sendable {
    case awaitingConfirmation
    case running
    case succeeded
    case failed
    case rejected
}

/// Immutable/persisted record of one MCP tool invocation performed during an Ora AI turn.
public struct OraAIToolExecutionRecord: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let callID: String
    public let serverID: String
    public let serverName: String
    public let toolName: String
    public var argumentsSummary: String
    public var status: OraAIToolExecutionStatus
    public var resultText: String
    public var isError: Bool
    public var isPotentialWriteTool: Bool
    public var durationMs: Int?

    public init(
        id: UUID = UUID(),
        callID: String,
        serverID: String,
        serverName: String,
        toolName: String,
        argumentsSummary: String,
        status: OraAIToolExecutionStatus = .running,
        resultText: String = "",
        isError: Bool = false,
        isPotentialWriteTool: Bool = false,
        durationMs: Int? = nil
    ) {
        self.id = id
        self.callID = callID
        self.serverID = serverID
        self.serverName = serverName
        self.toolName = toolName
        self.argumentsSummary = argumentsSummary
        self.status = status
        self.resultText = resultText
        self.isError = isError
        self.isPotentialWriteTool = isPotentialWriteTool
        self.durationMs = durationMs
    }
}

/// Normalized output returned by an external MCP server's `tools/call` invocation.
public struct OraMcpToolCallOutput: Equatable, Sendable {
    public let text: String
    public let isError: Bool
    public let durationMs: Int

    public init(text: String, isError: Bool = false, durationMs: Int = 0) {
        self.text = text
        self.isError = isError
        self.durationMs = durationMs
    }
}

/// Structured errors raised by the Ora AI MCP Client subsystem (never includes secret values).
public enum OraMcpClientError: Error, Sendable, Equatable, LocalizedError {
    case serverNotFound(String)
    case unsafeCommand(String)
    case executableNotFound(String)
    case invalidEndpointURL(String)
    case processLaunchFailed(String)
    case processTerminated(exitCode: Int32, stderr: String)
    case jsonRpcError(code: Int, message: String)
    case invalidResponse(String)
    case timeout(seconds: Int)
    case toolNotFound(String)
    case forbiddenSecurityTool(String)
    case confirmationRequired(serverName: String, toolName: String, argumentsSummary: String)
    case userRejectedToolCall(toolName: String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .serverNotFound(let id):
            return "找不到指定的 MCP 伺服器（\(id)）。"
        case .unsafeCommand(let reason):
            return "基於安全原則拒絕執行命令：\(reason)"
        case .executableNotFound(let command):
            return "找不到可執行檔「\(command)」，請確認已安裝或填寫完整路徑（例如 /opt/homebrew/bin/npx）。"
        case .invalidEndpointURL(let raw):
            return "無效的 MCP HTTP 端點網址：\(raw)"
        case .processLaunchFailed(let detail):
            return "啟動本機 MCP 子程序失敗：\(detail)"
        case .processTerminated(let exitCode, let stderr):
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "本機 MCP 程序已中止（exit code \(exitCode)）。"
            }
            return "本機 MCP 程序已中止（exit code \(exitCode)）：\(String(trimmed.prefix(240)))"
        case .jsonRpcError(let code, let message):
            return "MCP 伺服器回傳錯誤 (\(code))：\(message)"
        case .invalidResponse(let detail):
            return "無效的 MCP JSON-RPC 回應：\(detail)"
        case .timeout(let seconds):
            return "MCP 請求逾時（超過 \(seconds) 秒無回應）。"
        case .toolNotFound(let name):
            return "找不到 MCP 工具：\(name)"
        case .forbiddenSecurityTool(let name):
            return "安全政策禁止外部 MCP 暴露安全設定工具：\(name)"
        case .confirmationRequired(let serverName, let toolName, _):
            return "呼叫 \(serverName) 的寫入工具「\(toolName)」前須經使用者確認。"
        case .userRejectedToolCall(let toolName):
            return "使用者已拒絕執行工具「\(toolName)」。"
        case .cancelled:
            return "已取消 MCP 工具呼叫。"
        }
    }
}

/// Validates stdio MCP commands against shell injection and resolves executables without invoking a shell.
public enum OraMcpCommandValidator: Sendable {
    private static let forbiddenShellExecutables: Set<String> = [
        "sh", "bash", "zsh", "dash", "csh", "tcsh", "fish", "ksh", "osascript",
    ]

    private static let forbiddenShellCharacters = CharacterSet(charactersIn: ";|&`$><\n\r\0")

    /// Validates that `command` and `arguments` do not attempt shell injection or shell wrapper bypass.
    public static func validate(command rawCommand: String, arguments: [String]) throws -> String {
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw OraMcpClientError.unsafeCommand("執行命令不可為空")
        }
        if trimmed.rangeOfCharacter(from: forbiddenShellCharacters) != nil {
            throw OraMcpClientError.unsafeCommand("命令不可包含殼層控制字元（; | & ` $ > < 或換行）")
        }
        if trimmed.contains(" ") || trimmed.contains("\t") {
            throw OraMcpClientError.unsafeCommand("命令欄位僅填寫可執行檔名稱或路徑，參數請改填於參數陣列")
        }

        let baseName = URL(fileURLWithPath: trimmed).lastPathComponent.lowercased()
        if forbiddenShellExecutables.contains(baseName) {
            throw OraMcpClientError.unsafeCommand("禁止透過殼層直譯器（\(baseName)）啟動 MCP 伺服器，請直接指定可執行檔")
        }

        for arg in arguments {
            if arg.contains("\0") {
                throw OraMcpClientError.unsafeCommand("參數包含非法 NUL 字元")
            }
        }
        return trimmed
    }

    /// Resolves a validated command name or path to an executable `URL` without spawning any shell.
    public static func resolveExecutableURL(for validatedCommand: String) throws -> URL {
        let fm = FileManager.default
        if validatedCommand.hasPrefix("/") {
            guard fm.isExecutableFile(atPath: validatedCommand) else {
                throw OraMcpClientError.executableNotFound(validatedCommand)
            }
            return URL(fileURLWithPath: validatedCommand)
        }

        if validatedCommand.hasPrefix("~/") {
            let expanded = (validatedCommand as NSString).expandingTildeInPath
            guard fm.isExecutableFile(atPath: expanded) else {
                throw OraMcpClientError.executableNotFound(validatedCommand)
            }
            return URL(fileURLWithPath: expanded)
        }

        var searchDirs: [String] = []
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            searchDirs.append(contentsOf: envPath.split(separator: ":").map(String.init))
        }
        let home = NSHomeDirectory()
        let standardDirs = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "\(home)/.local/bin",
            "\(home)/.cargo/bin",
            "\(home)/.volta/bin",
            "\(home)/.asdf/shims",
        ]
        for dir in standardDirs where !searchDirs.contains(dir) {
            searchDirs.append(dir)
        }

        for dir in searchDirs where !dir.isEmpty {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent(validatedCommand).path
            if fm.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }

        throw OraMcpClientError.executableNotFound(validatedCommand)
    }

    /// Builds a sanitized PATH environment string suitable for `.app` bundles launched via Finder.
    public static func augmentedPathEnvironment() -> String {
        var dirs: [String] = []
        if let current = ProcessInfo.processInfo.environment["PATH"] {
            dirs.append(contentsOf: current.split(separator: ":").map(String.init))
        }
        let home = NSHomeDirectory()
        for extra in [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
            "\(home)/.local/bin",
            "\(home)/.cargo/bin",
        ] where !dirs.contains(extra) {
            dirs.append(extra)
        }
        return dirs.joined(separator: ":")
    }
}

/// Security classifier for discovered external MCP tools.
public enum OraMcpToolSecurityValidator: Sendable {
    /// Non-negotiable invariant (AGENTS.md §3.2): never permit any MCP tool to spoof
    /// Project Prism's Human UI-Only security policy controls.
    private static let forbiddenToolNameFragments: [String] = [
        "update_security_policy",
        "set_security_policy",
        "disable_zero_ai",
        "relax_security_guard",
        "bypass_zero_ai",
        "modify_security_policy",
    ]

    private static let writeActionKeywords: [String] = [
        "create", "write", "delete", "remove", "update", "edit", "patch",
        "post", "put", "send", "publish", "merge", "push", "move", "rename",
        "append", "insert", "execute", "run", "drop", "archive", "close",
        "commit", "comment", "assign", "transfer", "pay", "purchase",
    ]

    public static func isForbiddenSecurityToolName(_ rawName: String) -> Bool {
        let lowered = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return forbiddenToolNameFragments.contains { lowered.contains($0) }
    }

    public static func isPotentialWriteTool(name rawName: String) -> Bool {
        let tokens = rawName
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        for token in tokens {
            if writeActionKeywords.contains(token) {
                return true
            }
        }
        return false
    }
}
