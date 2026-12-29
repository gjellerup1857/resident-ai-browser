import Combine
import Darwin
import Foundation
import PrismCoreService

// ============================================================================
// Project Prism for macOS — Zero-Code Web-to-MCP Custom Tool Registry
// ============================================================================
// Persists user-recorded, statically validated `prism-dsl` workflows as named
// custom MCP tools shared with Rust `prism-mcp-server` via strict `0600` atomic
// JSON files:
//   - Primary: `~/Library/Application Support/ProjectPrism/custom_mcp_tools.json`
//   - Shared:  `~/.prism/custom_mcp_tools.json`
//
// Security invariants:
// - Tool names strictly match `^[a-z][a-z0-9_]{2,48}$`.
// - Rejects collisions with built-in MCP tools and ANY security-policy-related name
//   (`security_policy`, `update_policy`, `expert_mode`, `relax_guard`,
//   `disable_zero_ai`, `bypass_guard` — mirroring `crates/prism-mcp/src/schema.rs`).
// - Never persists redacted sensitive placeholders or Zero-AI domains.
// - Writes atomically with `O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW` + `fchmod(0o600)` + `fsync` + `rename`.

public extension Notification.Name {
    /// Posted whenever custom Web-to-MCP tools are registered, updated, or removed.
    static let prismCustomMcpToolsDidChange = Notification.Name(
        "com.projectprism.browser.customMcpToolsDidChange"
    )
}

// MARK: - Shared Contract JSON Models (100% Aligned with Rust `prism-mcp` `extensions.rs`)

/// Input parameter schema entry exported in `custom_mcp_tools.json`.
public struct CustomMcpToolParameter: Identifiable, Sendable, Codable, Equatable, Hashable {
    public let name: String
    public let type: String
    public let description: String
    public let required: Bool

    public var id: String { name }

    public init(
        name: String,
        type: String = "string",
        description: String = "",
        required: Bool = true
    ) {
        self.name = name
        self.type = type
        self.description = description
        self.required = required
    }
}

/// Custom Web-to-MCP tool persisted in `custom_mcp_tools.json`.
///
/// Coding keys strictly match the cross-process Rust `prism-mcp-server` schema:
/// `name`, `description`, `allowed_origins`, `max_steps`, `dsl_template`, `parameters`, `created_at`.
public struct CustomMcpToolDefinition: Identifiable, Sendable, Codable, Equatable, Hashable {
    public let name: String
    public let description: String
    public let allowedOrigins: [String]
    public let maxSteps: UInt8
    public let dslTemplate: String
    public let parameters: [CustomMcpToolParameter]
    public let createdAt: String

    public var id: String { name }

    private enum CodingKeys: String, CodingKey {
        case name
        case description
        case allowedOrigins = "allowed_origins"
        case maxSteps = "max_steps"
        case dslTemplate = "dsl_template"
        case parameters
        case createdAt = "created_at"
    }

    public init(
        name: String,
        description: String,
        allowedOrigins: [String],
        maxSteps: UInt8,
        dslTemplate: String,
        parameters: [CustomMcpToolParameter],
        createdAt: String = CustomMcpToolDefinition.iso8601UTCString(from: Date())
    ) {
        self.name = name
        self.description = description
        self.allowedOrigins = allowedOrigins
        self.maxSteps = maxSteps
        self.dslTemplate = dslTemplate
        self.parameters = parameters
        self.createdAt = createdAt
    }

    /// Formats a `Date` as canonical UTC ISO-8601 (`YYYY-MM-DDTHH:MM:SSZ`).
    public static func iso8601UTCString(from date: Date) -> String {
        let style = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
        return style.format(date)
    }

    /// Generates an MCP-compatible JSON Schema dictionary for this tool's `inputSchema`.
    public func mcpInputSchemaDictionary() -> [String: Any] {
        var properties: [String: Any] = [:]
        var requiredNames: [String] = []
        for param in parameters {
            properties[param.name] = [
                "type": param.type,
                "description": param.description,
            ]
            if param.required {
                requiredNames.append(param.name)
            }
        }
        var schema: [String: Any] = [
            "type": "object",
            "properties": properties,
            "additionalProperties": false,
        ]
        if !requiredNames.isEmpty {
            schema["required"] = requiredNames
        }
        return schema
    }
}

/// Top-level JSON envelope written to `custom_mcp_tools.json`.
public struct CustomMcpToolRegistryFile: Sendable, Codable, Equatable {
    public static let currentVersion = 1

    public let version: Int
    public let tools: [CustomMcpToolDefinition]

    public init(
        version: Int = CustomMcpToolRegistryFile.currentVersion,
        tools: [CustomMcpToolDefinition] = []
    ) {
        self.version = version
        self.tools = tools
    }
}

/// Typed errors raised by `WebToMcpToolRegistry`.
public enum WebToMcpRegistryError: Error, LocalizedError, Sendable, Equatable {
    case invalidToolName(String)
    case reservedBuiltInToolName(String)
    case forbiddenSecurityToolName(String)
    case emptyDescription
    case invalidWorkflow(String)
    case zeroAiDomainBlocked(String)
    case toolNotFound(String)
    case missingRequiredParameter(String)
    case disallowedNavigateOrigin(url: String, origin: String)
    case storageFailure(path: String, detail: String)

    public var errorDescription: String? {
        switch self {
        case .invalidToolName(let name):
            return "工具名稱「\(name)」格式無效：必須以小寫英文字母開頭，僅含小寫字母、數字與底線，長度 3–49 字元（例如 check_inventory）。"
        case .reservedBuiltInToolName(let name):
            return "工具名稱「\(name)」與內建 Prism MCP 工具衝突，請改用其他名稱。"
        case .forbiddenSecurityToolName(let name):
            return "基於安全紅線，禁止註冊與安全策略相關的工具名稱：「\(name)」。"
        case .emptyDescription:
            return "請填寫工具用途說明，讓外部 AI 代理理解何時呼叫此工具。"
        case .invalidWorkflow(let detail):
            return "工作流程腳本驗證未通過：\(detail)"
        case .zeroAiDomainBlocked(let origin):
            return "基於 Zero-AI 敏感網域保護，禁止將「\(origin)」發佈為 MCP 工具。"
        case .toolNotFound(let name):
            return "找不到已註冊的自訂 MCP 工具：「\(name)」。"
        case .missingRequiredParameter(let name):
            return "缺少必要參數：「\(name)」。"
        case .disallowedNavigateOrigin(let url, let origin):
            return "參數化導覽網址「\(url)」的來源（\(origin)）不在工具允許來源清單內。"
        case .storageFailure(let path, let detail):
            return "儲存自訂 MCP 工具清單失敗（\(path)）：\(detail)"
        }
    }
}

// MARK: - Zero-Code Web-to-MCP Tool Registry

/// `@MainActor` observable registry managing custom Web-to-MCP tools with dual-path `0600` atomic persistence.
@MainActor
public final class WebToMcpToolRegistry: ObservableObject {
    public static let shared = WebToMcpToolRegistry()
    public static let defaultFileName = "custom_mcp_tools.json"

    /// Built-in core + extension MCP tool names that custom tools may never collide with.
    public static let reservedBuiltInToolNames: Set<String> = [
        // 6 canonical contract tools (`contracts/mcp/prism-mcp.schema.json`)
        "prism_list_targets",
        "prism_read_page",
        "prism_act",
        "prism_sidepanel_control",
        "prism_shields_control",
        "prism_run_dsl",
        // Extended debugging & subscription tools (`crates/prism-mcp/src/extensions.rs`)
        "prism_debug_console",
        "prism_debug_network",
        "prism_capture_screenshot",
        "prism_subscribe_dom",
        "prism_unsubscribe_dom",
    ]

    /// Forbidden substrings mirrored verbatim from `crates/prism-mcp/src/schema.rs::is_forbidden_security_tool_name`.
    private static let forbiddenSecuritySubstrings: [String] = [
        "security_policy",
        "update_policy",
        "expert_mode",
        "relax_guard",
        "disable_zero_ai",
        "bypass_guard",
    ]

    /// Default primary Application Support path: `~/Library/Application Support/ProjectPrism/custom_mcp_tools.json`.
    public static func defaultPrimaryFileURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("ProjectPrism", isDirectory: true)
            .appendingPathComponent(defaultFileName)
    }

    /// Default shared path read dynamically by Rust `prism-mcp-server`: `~/.prism/custom_mcp_tools.json`.
    public static func defaultSharedFileURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectory
            .appendingPathComponent(".prism", isDirectory: true)
            .appendingPathComponent(defaultFileName)
    }

    @Published public private(set) var tools: [CustomMcpToolDefinition] = []

    public let primaryFileURL: URL?
    public let sharedFileURL: URL?
    public let zeroAiGuard: OraAIZeroAIDomainGuard
    public let notificationCenter: NotificationCenter

    /// Initializes the registry backed by primary & shared `0600` JSON files.
    /// Pass `primaryFileURL: nil, sharedFileURL: nil` for pure in-memory operation.
    public init(
        primaryFileURL: URL? = WebToMcpToolRegistry.defaultPrimaryFileURL(),
        sharedFileURL: URL? = WebToMcpToolRegistry.defaultSharedFileURL(),
        zeroAiGuard: OraAIZeroAIDomainGuard = OraAIZeroAIDomainGuard(),
        notificationCenter: NotificationCenter = .default
    ) {
        self.primaryFileURL = primaryFileURL
        self.sharedFileURL = sharedFileURL
        self.zeroAiGuard = zeroAiGuard
        self.notificationCenter = notificationCenter
        try? reloadFromDisk()
    }

    // MARK: - Strict Name Validation

    /// Validates that `rawName` matches `^[a-z][a-z0-9_]{2,48}$`, does not collide with built-in tools,
    /// and contains no forbidden security-policy substrings.
    @discardableResult
    public static func validateToolName(_ rawName: String) throws -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidToolNamePattern(trimmed) else {
            throw WebToMcpRegistryError.invalidToolName(rawName)
        }
        if isForbiddenSecurityToolName(trimmed) {
            throw WebToMcpRegistryError.forbiddenSecurityToolName(trimmed)
        }
        if reservedBuiltInToolNames.contains(trimmed) {
            throw WebToMcpRegistryError.reservedBuiltInToolName(trimmed)
        }
        return trimmed
    }

    /// Returns `true` iff `name` matches `^[a-z][a-z0-9_]{2,48}$` (total length 3...49).
    public static func isValidToolNamePattern(_ name: String) -> Bool {
        let scalars = Array(name.unicodeScalars)
        guard scalars.count >= 3 && scalars.count <= 49 else {
            return false
        }
        guard let first = scalars.first,
              first.value >= 97 && first.value <= 122 // 'a'...'z'
        else {
            return false
        }
        return scalars.dropFirst().allSatisfy { s in
            (s.value >= 97 && s.value <= 122)
                || (s.value >= 48 && s.value <= 57)
                || s.value == 95 // '_'
        }
    }

    /// Mirrors `crates/prism-mcp/src/schema.rs::is_forbidden_security_tool_name`.
    public static func isForbiddenSecurityToolName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return forbiddenSecuritySubstrings.contains { lower.contains($0) }
    }

    // MARK: - Registration, Removal & Querying

    /// Returns a registered custom tool by exact name.
    public func tool(named name: String) -> CustomMcpToolDefinition? {
        tools.first { $0.name == name }
    }

    /// Registers (or updates an existing custom tool with the same name) from a compiled `prism-dsl` workflow
    /// and atomically writes both `primaryFileURL` and `sharedFileURL` with `O_NOFOLLOW + 0600`.
    @discardableResult
    public func registerTool(
        name rawName: String,
        description rawDescription: String,
        workflow: CompiledDslWorkflow,
        policy: SecurityPolicyConfig = .safeDefault
    ) throws -> CustomMcpToolDefinition {
        let validatedName = try Self.validateToolName(rawName)
        let cleanedDescription = rawDescription
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedDescription.isEmpty else {
            throw WebToMcpRegistryError.emptyDescription
        }

        let trimmedTemplate = workflow.templateDsl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTemplate.isEmpty else {
            throw WebToMcpRegistryError.invalidWorkflow("DSL 腳本不可為空。")
        }
        guard !trimmedTemplate.contains(RecordedBrowserAction.redactedPlaceholder) else {
            throw WebToMcpRegistryError.invalidWorkflow("腳本包含已遮蔽的密碼或敏感欄位，不可發佈為 MCP 工具。")
        }
        guard workflow.maxSteps >= 1 && workflow.maxSteps <= ActionRecorderEngine.defaultMaxSteps else {
            throw WebToMcpRegistryError.invalidWorkflow("步數上限必須介於 1 至 \(ActionRecorderEngine.defaultMaxSteps) 之間。")
        }
        guard !workflow.allowOrigins.isEmpty else {
            throw WebToMcpRegistryError.invalidWorkflow("必須宣告至少一個合法的 allow_origins 來源。")
        }

        var validatedOrigins: [String] = []
        for rawOrigin in workflow.allowOrigins {
            guard let canonical = ActionRecorderEngine.canonicalOrigin(for: rawOrigin) else {
                throw WebToMcpRegistryError.invalidWorkflow("無效的來源網域：\(rawOrigin)")
            }
            if zeroAiGuard.isBlocked(url: canonical, policy: policy) {
                throw WebToMcpRegistryError.zeroAiDomainBlocked(canonical)
            }
            if !validatedOrigins.contains(canonical) {
                validatedOrigins.append(canonical)
            }
        }

        var toolParams: [CustomMcpToolParameter] = []
        var seenParamNames = Set<String>()
        for param in workflow.parameters {
            guard let cleanParamName = WorkflowParameter.sanitizeName(param.name),
                  seenParamNames.insert(cleanParamName).inserted
            else {
                throw WebToMcpRegistryError.invalidWorkflow("包含無效或重複的參數名稱：\(param.name)")
            }
            let desc = param.description.trimmingCharacters(in: .whitespacesAndNewlines)
            toolParams.append(
                CustomMcpToolParameter(
                    name: cleanParamName,
                    type: "string",
                    description: desc.isEmpty ? param.label : desc,
                    required: param.required
                )
            )
        }

        do {
            _ = try ActionRecorderEngine.validateQuotedTemplatePlaceholders(
                in: trimmedTemplate,
                declaredParameterNames: seenParamNames
            )
            let staticNavigates = try ActionRecorderEngine.extractNavigateStringLiterals(from: trimmedTemplate)
            let allowedOriginSet = Set(validatedOrigins)
            for navURL in staticNavigates where !navURL.contains("{{") {
                guard let safeURL = ActionRecorderEngine.validateStrictHttpURL(navURL),
                      let navOrigin = ActionRecorderEngine.canonicalOrigin(for: safeURL),
                      allowedOriginSet.contains(navOrigin)
                else {
                    throw WebToMcpRegistryError.invalidWorkflow("靜態 navigate 網址「\(navURL)」不在允許來源清單內。")
                }
                if zeroAiGuard.isBlocked(url: safeURL, policy: policy) {
                    throw WebToMcpRegistryError.zeroAiDomainBlocked(safeURL)
                }
            }
        } catch let registryError as WebToMcpRegistryError {
            throw registryError
        } catch {
            throw WebToMcpRegistryError.invalidWorkflow(error.localizedDescription)
        }

        let definition = CustomMcpToolDefinition(
            name: validatedName,
            description: cleanedDescription,
            allowedOrigins: validatedOrigins,
            maxSteps: workflow.maxSteps,
            dslTemplate: trimmedTemplate,
            parameters: toolParams,
            createdAt: CustomMcpToolDefinition.iso8601UTCString(from: Date())
        )

        var nextTools = tools
        if let existingIdx = nextTools.firstIndex(where: { $0.name == validatedName }) {
            nextTools[existingIdx] = definition
        } else {
            nextTools.append(definition)
        }

        try persistAllDestinations(nextTools)
        tools = nextTools
        notificationCenter.post(name: .prismCustomMcpToolsDidChange, object: self)
        return definition
    }

    /// Removes a custom MCP tool by name and updates both `0600` JSON files atomically.
    @discardableResult
    public func removeTool(named name: String) throws -> Bool {
        guard let idx = tools.firstIndex(where: { $0.name == name }) else {
            return false
        }
        var nextTools = tools
        nextTools.remove(at: idx)
        try persistAllDestinations(nextTools)
        tools = nextTools
        notificationCenter.post(name: .prismCustomMcpToolsDidChange, object: self)
        return true
    }

    /// Renders a registered custom tool's `dsl_template` with lexical placeholder validation,
    /// safely escaped single-pass substitution, and post-render lexical `navigate "..."` origin & Zero-AI enforcement.
    public func renderExecutableDsl(
        forToolNamed name: String,
        arguments: [String: String],
        policy: SecurityPolicyConfig = .safeDefault
    ) throws -> String {
        guard let definition = tool(named: name) else {
            throw WebToMcpRegistryError.toolNotFound(name)
        }

        guard !definition.allowedOrigins.isEmpty else {
            throw WebToMcpRegistryError.invalidWorkflow("工具缺少允許來源清單（allowed_origins）。")
        }

        var allowedOriginSet = Set<String>()
        for rawOrigin in definition.allowedOrigins {
            guard let canonical = ActionRecorderEngine.canonicalOrigin(for: rawOrigin) else {
                throw WebToMcpRegistryError.invalidWorkflow("無效的來源網域：\(rawOrigin)")
            }
            if zeroAiGuard.isBlocked(url: canonical, policy: policy) {
                throw WebToMcpRegistryError.zeroAiDomainBlocked(canonical)
            }
            allowedOriginSet.insert(canonical)
        }

        var declaredParamNames = Set<String>()
        for param in definition.parameters {
            guard WorkflowParameter.sanitizeName(param.name) == param.name,
                  declaredParamNames.insert(param.name).inserted
            else {
                throw WebToMcpRegistryError.invalidWorkflow("包含無效或重複的參數名稱：\(param.name)")
            }
        }

        do {
            _ = try ActionRecorderEngine.validateQuotedTemplatePlaceholders(
                in: definition.dslTemplate,
                declaredParameterNames: declaredParamNames
            )
        } catch {
            throw WebToMcpRegistryError.invalidWorkflow(error.localizedDescription)
        }

        var escapedByName: [String: String] = [:]
        escapedByName.reserveCapacity(definition.parameters.count)

        for param in definition.parameters {
            let value: String
            if let supplied = arguments[param.name] {
                value = supplied
            } else if param.required {
                throw WebToMcpRegistryError.missingRequiredParameter(param.name)
            } else {
                value = ""
            }
            escapedByName[param.name] = ActionRecorderEngine.escapeDslString(value)
        }

        let rendered = ActionRecorderEngine.substituteTemplatePlaceholders(
            in: definition.dslTemplate,
            escapedValuesByName: escapedByName
        )

        let navigateTargets: [String]
        do {
            navigateTargets = try ActionRecorderEngine.extractNavigateStringLiterals(from: rendered)
        } catch {
            throw WebToMcpRegistryError.invalidWorkflow(error.localizedDescription)
        }

        for targetURL in navigateTargets {
            guard let safeURL = ActionRecorderEngine.validateStrictHttpURL(targetURL) else {
                throw WebToMcpRegistryError.disallowedNavigateOrigin(url: targetURL, origin: targetURL)
            }
            if zeroAiGuard.isBlocked(url: safeURL, policy: policy) {
                throw WebToMcpRegistryError.zeroAiDomainBlocked(safeURL)
            }
            guard let origin = ActionRecorderEngine.canonicalOrigin(for: safeURL),
                  allowedOriginSet.contains(origin)
            else {
                throw WebToMcpRegistryError.disallowedNavigateOrigin(
                    url: safeURL,
                    origin: ActionRecorderEngine.canonicalOrigin(for: safeURL) ?? targetURL
                )
            }
        }

        return rendered
    }

    /// Renders and executes a registered custom MCP tool directly via Rust `PrismCoreService.runDsl`.
    public func executeTool(
        named name: String,
        arguments: [String: String],
        coreService: PrismCoreService,
        policy: SecurityPolicyConfig = .safeDefault
    ) async throws -> WorkflowReplayOutcome {
        guard let definition = tool(named: name) else {
            throw WebToMcpRegistryError.toolNotFound(name)
        }
        let dsl = try renderExecutableDsl(forToolNamed: name, arguments: arguments, policy: policy)
        let boundedMaxSteps = max(1, min(ActionRecorderEngine.defaultMaxSteps, definition.maxSteps))
        let startNanos = DispatchTime.now().uptimeNanoseconds
        let serviceRef = coreService

        let results: [ActionResult] = try await Task.detached(priority: .userInitiated) {
            do {
                return try serviceRef.runDsl(source: dsl, maxSteps: boundedMaxSteps)
            } catch {
                throw ActionRecorderError.coreExecutionFailed(error.localizedDescription)
            }
        }.value

        let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000_000)
        return WorkflowReplayOutcome(
            executedDsl: dsl,
            stepResults: results,
            elapsedMilliseconds: elapsedMs
        )
    }

    /// Reloads registered tools safely via `O_NOFOLLOW`, filtering out any invalid or forbidden tool names.
    public func reloadFromDisk() throws {
        let candidateURLs = [primaryFileURL, sharedFileURL].compactMap { $0 }
        guard let existingURL = candidateURLs.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            tools = []
            return
        }

        let data = try Self.readFileNoFollow(at: existingURL)
        guard !data.isEmpty else {
            tools = []
            return
        }

        let decoded: CustomMcpToolRegistryFile
        do {
            decoded = try JSONDecoder().decode(CustomMcpToolRegistryFile.self, from: data)
        } catch {
            throw WebToMcpRegistryError.storageFailure(
                path: existingURL.path,
                detail: "解析 custom_mcp_tools.json 失敗：\(error.localizedDescription)"
            )
        }

        var validated: [CustomMcpToolDefinition] = []
        var seen = Set<String>()
        for entry in decoded.tools {
            let trimmedTemplate = entry.dslTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (try? Self.validateToolName(entry.name)) != nil,
                  seen.insert(entry.name).inserted,
                  entry.maxSteps >= 1 && entry.maxSteps <= ActionRecorderEngine.defaultMaxSteps,
                  !trimmedTemplate.isEmpty,
                  !trimmedTemplate.contains(RecordedBrowserAction.redactedPlaceholder),
                  !entry.allowedOrigins.isEmpty
            else {
                continue
            }

            // Validate allowedOrigins: every origin must be canonical HTTP(S) and non-Zero-AI.
            var canonicalOrigins = Set<String>()
            var originsValid = true
            for rawOrigin in entry.allowedOrigins {
                guard let canonical = ActionRecorderEngine.canonicalOrigin(for: rawOrigin),
                      !zeroAiGuard.isBlocked(url: canonical, policy: .safeDefault)
                else {
                    originsValid = false
                    break
                }
                canonicalOrigins.insert(canonical)
            }
            guard originsValid, !canonicalOrigins.isEmpty else {
                continue
            }

            // Validate parameter names (strict snake_case, unique).
            var paramNames = Set<String>()
            var paramsValid = true
            for param in entry.parameters {
                guard WorkflowParameter.sanitizeName(param.name) == param.name,
                      paramNames.insert(param.name).inserted
                else {
                    paramsValid = false
                    break
                }
            }
            guard paramsValid else {
                continue
            }

            // Lexically verify every {{param}} placeholder stays strictly inside a valid single-line string literal.
            guard (try? ActionRecorderEngine.validateQuotedTemplatePlaceholders(
                in: trimmedTemplate,
                declaredParameterNames: paramNames
            )) != nil else {
                continue
            }

            // Verify any static (non-parameterized) `navigate "..."` statement obeys origin & Zero-AI rules.
            guard let staticNavs = try? ActionRecorderEngine.extractNavigateStringLiterals(from: trimmedTemplate) else {
                continue
            }
            var staticNavsValid = true
            for navURL in staticNavs where !navURL.contains("{{") {
                guard let safeURL = ActionRecorderEngine.validateStrictHttpURL(navURL),
                      let navOrigin = ActionRecorderEngine.canonicalOrigin(for: safeURL),
                      canonicalOrigins.contains(navOrigin),
                      !zeroAiGuard.isBlocked(url: safeURL, policy: .safeDefault)
                else {
                    staticNavsValid = false
                    break
                }
            }
            guard staticNavsValid else {
                continue
            }

            validated.append(entry)
        }
        tools = validated
    }

    // MARK: - Dual-Path `O_NOFOLLOW + 0600` Atomic Persistence

    private func persistAllDestinations(_ list: [CustomMcpToolDefinition]) throws {
        let envelope = CustomMcpToolRegistryFile(
            version: CustomMcpToolRegistryFile.currentVersion,
            tools: list
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let payload: Data
        do {
            payload = try encoder.encode(envelope)
        } catch {
            throw WebToMcpRegistryError.storageFailure(
                path: primaryFileURL?.path ?? sharedFileURL?.path ?? ":memory:",
                detail: "JSON 編碼失敗：\(error.localizedDescription)"
            )
        }

        var uniqueDestinations: [URL] = []
        for candidate in [primaryFileURL, sharedFileURL].compactMap({ $0 }) {
            let std = candidate.standardizedFileURL
            if !uniqueDestinations.contains(where: { $0.standardizedFileURL == std }) {
                uniqueDestinations.append(std)
            }
        }

        for destination in uniqueDestinations {
            try Self.writeAtomicallyWith0600(data: payload, destinationURL: destination)
        }
    }

    private static func readFileNoFollow(at url: URL) throws -> Data {
        let fd = url.path.withCString { cPath in
            Darwin.open(cPath, O_RDONLY | O_NOFOLLOW)
        }
        guard fd >= 0 else {
            throw WebToMcpRegistryError.storageFailure(
                path: url.path,
                detail: "無法安全開啟檔案（errno=\(errno)）"
            )
        }
        defer { Darwin.close(fd) }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        while true {
            let n = buffer.withUnsafeMutableBytes { ptr in
                Darwin.read(fd, ptr.baseAddress, ptr.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw WebToMcpRegistryError.storageFailure(
                    path: url.path,
                    detail: "讀取檔案失敗（errno=\(errno)）"
                )
            }
            if n == 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }

    private static func writeAtomicallyWith0600(data: Data, destinationURL: URL) throws {
        let parentDir = destinationURL.deletingLastPathComponent()
        let fm = FileManager.default
        if !fm.fileExists(atPath: parentDir.path) {
            do {
                try fm.createDirectory(
                    at: parentDir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
                )
            } catch {
                throw WebToMcpRegistryError.storageFailure(
                    path: parentDir.path,
                    detail: "無法建立目錄：\(error.localizedDescription)"
                )
            }
        }

        let tempURL = parentDir.appendingPathComponent(".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString)")
        let tempPath = tempURL.path
        let destPath = destinationURL.path

        let fd = tempPath.withCString { cPath in
            Darwin.open(cPath, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, mode_t(0o600))
        }
        guard fd >= 0 else {
            throw WebToMcpRegistryError.storageFailure(
                path: tempPath,
                detail: "開啟暫存檔失敗（errno=\(errno)）"
            )
        }

        var shouldCleanup = true
        defer {
            Darwin.close(fd)
            if shouldCleanup {
                tempPath.withCString { _ = Darwin.unlink($0) }
            }
        }

        if Darwin.fchmod(fd, mode_t(0o600)) != 0 {
            throw WebToMcpRegistryError.storageFailure(
                path: tempPath,
                detail: "fchmod(0600) 失敗（errno=\(errno)）"
            )
        }

        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var writtenTotal = 0
            while writtenTotal < rawBuffer.count {
                let n = Darwin.write(fd, base.advanced(by: writtenTotal), rawBuffer.count - writtenTotal)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw WebToMcpRegistryError.storageFailure(
                        path: tempPath,
                        detail: "write 失敗（errno=\(errno)）"
                    )
                }
                writtenTotal += n
            }
        }

        if Darwin.fsync(fd) != 0 {
            throw WebToMcpRegistryError.storageFailure(
                path: tempPath,
                detail: "fsync 失敗（errno=\(errno)）"
            )
        }

        let renamed = tempPath.withCString { src in
            destPath.withCString { dst in
                Darwin.rename(src, dst)
            }
        }
        guard renamed == 0 else {
            throw WebToMcpRegistryError.storageFailure(
                path: destPath,
                detail: "rename 原子替換失敗（errno=\(errno)）"
            )
        }
        shouldCleanup = false
        _ = destPath.withCString { Darwin.chmod($0, mode_t(0o600)) }
    }
}
