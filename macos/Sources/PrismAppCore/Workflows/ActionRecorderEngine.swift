import Combine
import Foundation
import PrismCoreService

// ============================================================================
// Project Prism for macOS — Watch-Me-Once Action Recorder & `prism-dsl` Compiler
// ============================================================================
// Captures real browser interactions, enforces Zero-AI domain hard-blocks and
// sensitive-field redaction, compiles strictly conforming `browser_action_dsl.ebnf`
// scripts (with bounded `repeat 1..=5` compression and `<= 15` flattened step budget),
// supports `{{param}}` parameterization, and replays safely through Rust `PrismCoreService.runDsl`.

/// Pure native `@MainActor` recorder and compiler turning user actions into verified `prism-dsl`.
@MainActor
public final class ActionRecorderEngine: ObservableObject {
    public nonisolated static let defaultMaxSteps: UInt8 = 15
    public nonisolated static let maxRepeatCount: Int = 5
    public nonisolated static let maxSingleWaitMs: UInt64 = 10_000
    public nonisolated static let maxTotalWaitMs: UInt64 = 30_000

    /// Sensitive input types mirrored from `contracts/security/zero_ai_domains.toml` `[red_tier_rules]`.
    private nonisolated static let sensitiveInputTypes: Set<String> = [
        "password",
        "cc-number",
        "cc-csc",
        "cc-exp",
        "cc-exp-month",
        "cc-exp-year",
        "one-time-code",
    ]

    /// Deterministic sensitive field name keywords that trigger automatic redaction.
    private nonisolated static let sensitiveFieldKeywords: [String] = [
        "password", "passwd", "pwd", "passcode", "pin",
        "secret", "api_key", "apikey", "token", "bearer",
        "otp", "totp", "2fa", "mfa", "verification_code",
        "cvv", "cvc", "csc", "card_number", "cardnumber", "credit_card", "creditcard", "ssn",
        "密碼", "安全碼", "驗證碼", "卡號", "信用卡", "身分證",
    ]

    /// High-risk button keywords mirrored verbatim from `contracts/security/zero_ai_domains.toml` `[red_tier_rules]`.
    private nonisolated static let redTierEnglishKeywords: [String] = [
        "pay", "checkout", "place order", "purchase", "buy now", "confirm payment",
        "delete", "remove account", "transfer", "wire", "submit", "authorize",
    ]

    private nonisolated static let redTierCjkKeywords: [String] = [
        "付款", "結帳", "確認付款", "立即購買", "下單", "轉帳", "刪除", "移除帳號", "送出",
    ]

    @Published public private(set) var isRecording: Bool = false
    @Published public private(set) var sessionOriginURL: String?
    @Published public private(set) var recordedActions: [RecordedBrowserAction] = []
    @Published public private(set) var parameters: [WorkflowParameter] = []
    @Published public private(set) var lastCompiledWorkflow: CompiledDslWorkflow?
    @Published public private(set) var lastBlockedReason: String?
    @Published public private(set) var isReplaying: Bool = false

    private var replayCancelled: Bool = false

    public let zeroAiGuard: OraAIZeroAIDomainGuard

    public init(zeroAiGuard: OraAIZeroAIDomainGuard = OraAIZeroAIDomainGuard()) {
        self.zeroAiGuard = zeroAiGuard
    }

    // MARK: - Recording Lifecycle

    /// Begins a new Watch-Me-Once recording session on `initialURL`.
    /// Immediately hard-blocks any Zero-AI sensitive domain without recording a single event.
    public func startRecording(
        initialURL: String?,
        policy: SecurityPolicyConfig = .safeDefault
    ) throws {
        if let initialURL = initialURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !initialURL.isEmpty
        {
            if zeroAiGuard.isBlocked(url: initialURL, policy: policy) {
                let err = ActionRecorderError.zeroAiDomainBlocked(url: initialURL)
                lastBlockedReason = err.localizedDescription
                throw err
            }
            sessionOriginURL = initialURL
        } else {
            sessionOriginURL = nil
        }

        recordedActions = []
        parameters = []
        lastCompiledWorkflow = nil
        lastBlockedReason = nil
        isRecording = true
    }

    /// Stops recording and returns the captured actions snapshot.
    @discardableResult
    public func stopRecording() -> [RecordedBrowserAction] {
        isRecording = false
        return recordedActions
    }

    /// Resets all recorded actions, parameter bindings, and compiled artifacts.
    public func reset() {
        isRecording = false
        sessionOriginURL = nil
        recordedActions = []
        parameters = []
        lastCompiledWorkflow = nil
        lastBlockedReason = nil
    }

    // MARK: - Capturing Real Browser Interactions

    /// Records a single browser interaction with Zero-AI domain enforcement,
    /// automatic sensitive-field redaction, and consecutive typing coalescing.
    @discardableResult
    public func record(
        kind: RecordedInteractionKind,
        pageURL: String? = nil,
        target: RecordedTargetSurface = .activeTab,
        policy: SecurityPolicyConfig = .safeDefault
    ) throws -> RecordedBrowserAction {
        guard isRecording else {
            throw ActionRecorderError.notRecording
        }

        let effectivePageURL = pageURL ?? sessionOriginURL
        if let checkURL = effectivePageURL,
           zeroAiGuard.isBlocked(url: checkURL, policy: policy)
        {
            let err = ActionRecorderError.zeroAiDomainBlocked(url: checkURL)
            lastBlockedReason = err.localizedDescription
            throw err
        }

        var normalizedKind = kind
        var wasRedacted = false

        switch kind {
        case .click(let nodeId, _, _):
            guard nodeId > 0 else { throw ActionRecorderError.invalidNodeId(nodeId) }

        case .type(let nodeId, let text, let fieldName, let inputType, let isSensitive):
            guard nodeId > 0 else { throw ActionRecorderError.invalidNodeId(nodeId) }
            let sensitive = isSensitive || Self.isSensitiveField(fieldName: fieldName, inputType: inputType)
            if sensitive {
                wasRedacted = true
                normalizedKind = .type(
                    nodeId: nodeId,
                    text: RecordedBrowserAction.redactedPlaceholder,
                    fieldName: fieldName,
                    inputType: inputType,
                    isSensitive: true
                )
            } else {
                // Coalesce consecutive keystroke updates on the same node & target so a user typing
                // "S" -> "SK" -> "SKU-1" produces a single clean `type #node "SKU-1";` step.
                if let last = recordedActions.last,
                   last.target == target,
                   !last.wasRedacted,
                   case .type(let prevNodeId, _, _, _, false) = last.kind,
                   prevNodeId == nodeId
                {
                    let updated = RecordedBrowserAction(
                        id: last.id,
                        timestamp: Date(),
                        pageURL: effectivePageURL ?? last.pageURL,
                        target: target,
                        kind: .type(
                            nodeId: nodeId,
                            text: text,
                            fieldName: fieldName,
                            inputType: inputType,
                            isSensitive: false
                        ),
                        wasRedacted: false
                    )
                    recordedActions[recordedActions.count - 1] = updated
                    return updated
                }
            }

        case .select(let nodeId, _, _):
            guard nodeId > 0 else { throw ActionRecorderError.invalidNodeId(nodeId) }

        case .scroll(let direction, let amount):
            normalizedKind = .scroll(direction: direction, amount: max(1, amount))

        case .pressKey(let key):
            let cleanedKey = Self.stripControlChars(key).trimmingCharacters(in: .whitespacesAndNewlines)
            normalizedKind = .pressKey(key: cleanedKey.isEmpty ? "Enter" : cleanedKey)

        case .navigate(let rawURL):
            guard let safeURL = Self.validateStrictHttpURL(rawURL) else {
                throw ActionRecorderError.unsafeURL(rawURL)
            }
            if zeroAiGuard.isBlocked(url: safeURL, policy: policy) {
                let err = ActionRecorderError.zeroAiDomainBlocked(url: safeURL)
                lastBlockedReason = err.localizedDescription
                throw err
            }
            normalizedKind = .navigate(url: safeURL)
            if sessionOriginURL == nil {
                sessionOriginURL = safeURL
            }

        case .wait(let durationMs):
            guard durationMs <= Self.maxSingleWaitMs else {
                throw ActionRecorderError.waitDurationExceeded(
                    durationMs: durationMs,
                    maxAllowedMs: Self.maxSingleWaitMs
                )
            }

        case .read:
            break
        }

        let action = RecordedBrowserAction(
            timestamp: Date(),
            pageURL: effectivePageURL,
            target: target,
            kind: normalizedKind,
            wasRedacted: wasRedacted
        )
        recordedActions.append(action)
        return action
    }

    /// Removes a recorded step by ID along with any parameter bound to it.
    public func removeAction(id: UUID) {
        recordedActions.removeAll { $0.id == id }
        parameters.removeAll { $0.boundActionID == id }
    }

    /// Parses and records a `recorder_action` JSON payload emitted by `CefLiveDebugBridge`.
    @discardableResult
    public func recordBridgeEventJSON(
        _ jsonData: Data,
        fallbackPageURL: String? = nil,
        target: RecordedTargetSurface = .activeTab,
        policy: SecurityPolicyConfig = .safeDefault
    ) throws -> RecordedBrowserAction {
        guard let object = try? JSONSerialization.jsonObject(with: jsonData, options: []) as? [String: Any],
              let rawType = (object["action"] as? String ?? object["type"] as? String)?.lowercased()
        else {
            throw ActionRecorderError.coreExecutionFailed("無效的錄製事件 JSON 格式。")
        }

        let eventPageURL = (object["page_url"] as? String)
            ?? (object["pageURL"] as? String)
            ?? fallbackPageURL
        let rawNodeId = (object["node_id"] as? NSNumber)?.uint32Value
            ?? (object["nodeId"] as? NSNumber)?.uint32Value
            ?? 0

        let kind: RecordedInteractionKind
        switch rawType {
        case "click":
            kind = .click(
                nodeId: rawNodeId,
                selector: object["selector"] as? String,
                label: object["label"] as? String
            )
        case "type", "input", "change":
            kind = .type(
                nodeId: rawNodeId,
                text: (object["text"] as? String) ?? (object["value"] as? String) ?? "",
                fieldName: (object["field_name"] as? String) ?? (object["fieldName"] as? String),
                inputType: (object["input_type"] as? String) ?? (object["inputType"] as? String),
                isSensitive: (object["is_sensitive"] as? Bool) ?? (object["isSensitive"] as? Bool) ?? false
            )
        case "select":
            kind = .select(
                nodeId: rawNodeId,
                value: (object["value"] as? String) ?? "",
                label: object["label"] as? String
            )
        case "scroll":
            let dirStr = ((object["direction"] as? String) ?? "down").lowercased()
            let direction: RecordedScrollDirection = (dirStr == "up") ? .up : .down
            let amount = (object["amount"] as? NSNumber)?.uint32Value ?? 320
            kind = .scroll(direction: direction, amount: amount)
        case "press", "press_key", "keydown":
            kind = .pressKey(key: (object["key"] as? String) ?? "Enter")
        case "navigate":
            kind = .navigate(url: (object["url"] as? String) ?? "")
        case "wait":
            let ms = (object["duration_ms"] as? NSNumber)?.uint64Value
                ?? (object["durationMs"] as? NSNumber)?.uint64Value
                ?? 300
            kind = .wait(durationMs: ms)
        default:
            throw ActionRecorderError.coreExecutionFailed("不支援的錄製事件類型：\(rawType)")
        }

        return try record(
            kind: kind,
            pageURL: eventPageURL,
            target: target,
            policy: policy
        )
    }

    // MARK: - Variable Parameterization

    /// Promotes a recorded non-sensitive `type`, `select`, or `navigate` step into a reusable
    /// `{{paramName}}` parameter exposed in the compiled template DSL and MCP JSON Schema.
    @discardableResult
    public func promoteActionToParameter(
        actionID: UUID,
        name rawName: String,
        label: String = "",
        description: String = "",
        required: Bool = true
    ) throws -> WorkflowParameter {
        guard let sanitizedName = WorkflowParameter.sanitizeName(rawName) else {
            throw ActionRecorderError.invalidParameterName(rawName)
        }
        guard let action = recordedActions.first(where: { $0.id == actionID }),
              let defaultValue = action.parameterizableValue
        else {
            throw ActionRecorderError.actionNotParameterizable(actionID)
        }
        if parameters.contains(where: { $0.name == sanitizedName && $0.boundActionID != actionID }) {
            throw ActionRecorderError.duplicateParameterName(sanitizedName)
        }

        parameters.removeAll { $0.boundActionID == actionID }
        let param = WorkflowParameter(
            name: sanitizedName,
            label: label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? sanitizedName : label,
            description: description.trimmingCharacters(in: .whitespacesAndNewlines),
            defaultValue: defaultValue,
            required: required,
            boundActionID: actionID
        )
        parameters.append(param)
        return param
    }

    /// Unbinds a parameter so the corresponding step reverts to its recorded literal value.
    public func removeParameter(id: UUID) {
        parameters.removeAll { $0.id == id }
    }

    // MARK: - Compilation to `contracts/dsl/browser_action_dsl.ebnf`

    /// Compiles the current recorded session into a verified `prism-dsl` workflow (`concreteDsl` + `templateDsl`).
    @discardableResult
    public func compileCurrentSession(
        maxSteps: UInt8 = ActionRecorderEngine.defaultMaxSteps,
        includeInitialAxTreeRead: Bool = false,
        policy: SecurityPolicyConfig = .safeDefault
    ) throws -> CompiledDslWorkflow {
        let compiled = try Self.compile(
            actions: recordedActions,
            parameters: parameters,
            fallbackOriginURL: sessionOriginURL,
            maxSteps: maxSteps,
            includeInitialAxTreeRead: includeInitialAxTreeRead,
            zeroAiGuard: zeroAiGuard,
            policy: policy
        )
        lastCompiledWorkflow = compiled
        return compiled
    }

    /// Pure deterministic compiler turning `[RecordedBrowserAction]` + `[WorkflowParameter]` into
    /// a `prism-dsl` script 100% conforming to `contracts/dsl/browser_action_dsl.ebnf` and `crates/prism-dsl`.
    public nonisolated static func compile(
        actions: [RecordedBrowserAction],
        parameters: [WorkflowParameter] = [],
        fallbackOriginURL: String? = nil,
        maxSteps: UInt8 = ActionRecorderEngine.defaultMaxSteps,
        includeInitialAxTreeRead: Bool = false,
        zeroAiGuard: OraAIZeroAIDomainGuard = OraAIZeroAIDomainGuard(),
        policy: SecurityPolicyConfig = .safeDefault
    ) throws -> CompiledDslWorkflow {
        guard !actions.isEmpty else {
            throw ActionRecorderError.noRecordedActions
        }

        let boundedCeiling = Int(max(1, min(defaultMaxSteps, maxSteps)))
        var warnings: [String] = []

        // 1. Derive canonical `allow_origins` (scheme://host[:port] only) and re-check Zero-AI guard.
        var origins: [String] = []
        func appendOrigin(from rawURL: String?) throws {
            guard let rawURL = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawURL.isEmpty
            else { return }
            if zeroAiGuard.isBlocked(url: rawURL, policy: policy) {
                throw ActionRecorderError.zeroAiDomainBlocked(url: rawURL)
            }
            if let canonical = canonicalOrigin(for: rawURL), !origins.contains(canonical) {
                origins.append(canonical)
            }
        }

        try appendOrigin(from: fallbackOriginURL)
        for action in actions {
            try appendOrigin(from: action.pageURL)
            if case .navigate(let url) = action.kind {
                guard let safeURL = validateStrictHttpURL(url) else {
                    throw ActionRecorderError.unsafeURL(url)
                }
                try appendOrigin(from: safeURL)
            }
            if action.wasRedacted {
                warnings.append("偵測到敏感輸入欄位，已自動遮蔽明文並從 DSL 輸出中保護。")
            }
        }

        guard !origins.isEmpty else {
            throw ActionRecorderError.noAllowedOrigins
        }

        // 2. Build flat IR statements (always emitting explicit `use @active_tab;` or `use @sidepanel;`
        //    first to satisfy strict EBNF target semantics, plus `use` on target switch and optional `read axtree;`).
        var paramByActionID: [UUID: WorkflowParameter] = [:]
        for param in parameters {
            paramByActionID[param.boundActionID] = param
        }

        struct RenderedStmt: Equatable {
            let isRepeatable: Bool
            let concreteLine: String
            let templateLine: String
            let waitMs: UInt64
        }

        var ir: [RenderedStmt] = []
        let initialTarget = actions.first?.target ?? .activeTab
        ir.append(RenderedStmt(
            isRepeatable: false,
            concreteLine: "use \(initialTarget.dslLiteral);",
            templateLine: "use \(initialTarget.dslLiteral);",
            waitMs: 0
        ))
        var activeTarget: RecordedTargetSurface? = initialTarget

        if includeInitialAxTreeRead {
            ir.append(RenderedStmt(
                isRepeatable: false,
                concreteLine: "read axtree;",
                templateLine: "read axtree;",
                waitMs: 0
            ))
        }

        var totalWaitMs: UInt64 = 0

        for action in actions {
            if let current = activeTarget, current != action.target {
                ir.append(RenderedStmt(
                    isRepeatable: false,
                    concreteLine: "use \(action.target.dslLiteral);",
                    templateLine: "use \(action.target.dslLiteral);",
                    waitMs: 0
                ))
                activeTarget = action.target
            }

            let boundParam = paramByActionID[action.id]
            switch action.kind {
            case .click(let nodeId, _, _):
                guard nodeId > 0 else { throw ActionRecorderError.invalidNodeId(nodeId) }
                let line = "click #\(nodeId);"
                ir.append(RenderedStmt(isRepeatable: true, concreteLine: line, templateLine: line, waitMs: 0))

            case .type(let nodeId, let text, _, _, let isSensitive):
                guard nodeId > 0 else { throw ActionRecorderError.invalidNodeId(nodeId) }
                let literal = (action.wasRedacted || isSensitive)
                    ? RecordedBrowserAction.redactedPlaceholder
                    : text
                let concreteVal = escapeDslString(literal)
                let templateVal = (boundParam != nil && !action.wasRedacted && !isSensitive)
                    ? escapeDslString(boundParam!.placeholderToken)
                    : concreteVal
                ir.append(RenderedStmt(
                    isRepeatable: true,
                    concreteLine: "type #\(nodeId) \"\(concreteVal)\";",
                    templateLine: "type #\(nodeId) \"\(templateVal)\";",
                    waitMs: 0
                ))

            case .select(let nodeId, let value, _):
                guard nodeId > 0 else { throw ActionRecorderError.invalidNodeId(nodeId) }
                let concreteVal = escapeDslString(value)
                let templateVal = boundParam.map { escapeDslString($0.placeholderToken) } ?? concreteVal
                ir.append(RenderedStmt(
                    isRepeatable: true,
                    concreteLine: "select #\(nodeId) \"\(concreteVal)\";",
                    templateLine: "select #\(nodeId) \"\(templateVal)\";",
                    waitMs: 0
                ))

            case .scroll(let direction, let amount):
                let clampedAmount = max(1, amount)
                let line = "scroll \(direction.rawValue) \(clampedAmount);"
                ir.append(RenderedStmt(isRepeatable: true, concreteLine: line, templateLine: line, waitMs: 0))

            case .pressKey(let key):
                let safeKey = escapeDslString(key.isEmpty ? "Enter" : key)
                let line = "press \"\(safeKey)\";"
                ir.append(RenderedStmt(isRepeatable: true, concreteLine: line, templateLine: line, waitMs: 0))

            case .navigate(let url):
                guard let safeURL = validateStrictHttpURL(url) else {
                    throw ActionRecorderError.unsafeURL(url)
                }
                let concreteVal = escapeDslString(safeURL)
                let templateVal = boundParam.map { escapeDslString($0.placeholderToken) } ?? concreteVal
                ir.append(RenderedStmt(
                    isRepeatable: true,
                    concreteLine: "navigate \"\(concreteVal)\";",
                    templateLine: "navigate \"\(templateVal)\";",
                    waitMs: 0
                ))

            case .wait(let durationMs):
                guard durationMs <= maxSingleWaitMs else {
                    throw ActionRecorderError.waitDurationExceeded(
                        durationMs: durationMs,
                        maxAllowedMs: maxSingleWaitMs
                    )
                }
                totalWaitMs = totalWaitMs.addingReportingOverflow(durationMs).partialValue
                guard totalWaitMs <= maxTotalWaitMs else {
                    throw ActionRecorderError.totalWaitDurationExceeded(
                        totalMs: totalWaitMs,
                        maxAllowedMs: maxTotalWaitMs
                    )
                }
                let line = "wait \(durationMs) ms;"
                ir.append(RenderedStmt(isRepeatable: true, concreteLine: line, templateLine: line, waitMs: durationMs))

            case .read(let mode):
                let line = "read \(mode.rawValue);"
                ir.append(RenderedStmt(isRepeatable: false, concreteLine: line, templateLine: line, waitMs: 0))
            }
        }

        // 3. Enforce strict flattened step budget (`<= boundedCeiling`, default 15).
        let flattenedStepCount = ir.count
        guard flattenedStepCount <= boundedCeiling else {
            throw ActionRecorderError.stepBudgetExceeded(
                recordedSteps: flattenedStepCount,
                maxAllowed: boundedCeiling
            )
        }

        // 4. Compress consecutive identical repeatable actions into bounded `repeat 2..=5 { ... }` blocks.
        var concreteBodyLines: [String] = []
        var templateBodyLines: [String] = []
        var compressedRepeatCount = 0
        var idx = 0

        while idx < ir.count {
            let current = ir[idx]
            if current.isRepeatable {
                var runLength = 1
                while idx + runLength < ir.count,
                      ir[idx + runLength] == current
                {
                    runLength += 1
                }

                if runLength >= 2 {
                    var remaining = runLength
                    while remaining > 0 {
                        let chunk = min(maxRepeatCount, remaining)
                        if chunk >= 2 {
                            concreteBodyLines.append("repeat \(chunk) {")
                            concreteBodyLines.append("  \(current.concreteLine)")
                            concreteBodyLines.append("}")
                            templateBodyLines.append("repeat \(chunk) {")
                            templateBodyLines.append("  \(current.templateLine)")
                            templateBodyLines.append("}")
                            compressedRepeatCount += 1
                        } else {
                            concreteBodyLines.append(current.concreteLine)
                            templateBodyLines.append(current.templateLine)
                        }
                        remaining -= chunk
                    }
                    idx += runLength
                    continue
                }
            }

            concreteBodyLines.append(current.concreteLine)
            templateBodyLines.append(current.templateLine)
            idx += 1
        }

        // 5. Emit policy header + body strictly matching `contracts/dsl/browser_action_dsl.ebnf`.
        let effectiveMaxSteps = UInt8(min(Int(defaultMaxSteps), max(1, flattenedStepCount)))
        let originsLiteral = origins.map { "\"\(escapeDslString($0))\"" }.joined(separator: ", ")
        let headerLines = [
            "policy {",
            "  allow_origins: [\(originsLiteral)];",
            "  max_steps: \(effectiveMaxSteps);",
            "}",
        ]

        let concreteDsl = (headerLines + concreteBodyLines).joined(separator: "\n")
        let templateDsl = (headerLines + templateBodyLines).joined(separator: "\n")

        return CompiledDslWorkflow(
            concreteDsl: concreteDsl,
            templateDsl: templateDsl,
            allowOrigins: origins,
            flattenedStepCount: flattenedStepCount,
            maxSteps: effectiveMaxSteps,
            compressedRepeatCount: compressedRepeatCount,
            parameters: parameters,
            warnings: warnings
        )
    }

    /// Renders a parameterized `CompiledDslWorkflow` into a concrete, injection-safe `prism-dsl` script
    /// using lexical quoted-placeholder validation (aligned with `crates/prism-dsl/src/lexer.rs`),
    /// single-pass placeholder substitution (preventing second-order `{{param}}` expansion),
    /// and post-render lexical `navigate "..."` origin & Zero-AI verification.
    public nonisolated static func renderExecutableDsl(
        from compiled: CompiledDslWorkflow,
        arguments: [String: String],
        zeroAiGuard: OraAIZeroAIDomainGuard = OraAIZeroAIDomainGuard(),
        policy: SecurityPolicyConfig = .safeDefault
    ) throws -> String {
        guard !compiled.allowOrigins.isEmpty else {
            throw ActionRecorderError.noAllowedOrigins
        }
        var allowedOriginSet = Set<String>()
        for rawOrigin in compiled.allowOrigins {
            guard let canonical = canonicalOrigin(for: rawOrigin) else {
                throw ActionRecorderError.unsafeURL(rawOrigin)
            }
            if zeroAiGuard.isBlocked(url: canonical, policy: policy) {
                throw ActionRecorderError.zeroAiDomainBlocked(url: canonical)
            }
            allowedOriginSet.insert(canonical)
        }

        let declaredParamNames = Set(compiled.parameters.map(\.name))
        _ = try validateQuotedTemplatePlaceholders(
            in: compiled.templateDsl,
            declaredParameterNames: declaredParamNames
        )

        var escapedByName: [String: String] = [:]
        escapedByName.reserveCapacity(compiled.parameters.count)

        for param in compiled.parameters {
            let rawValue: String
            if let provided = arguments[param.name] {
                rawValue = provided
            } else if !param.defaultValue.isEmpty {
                rawValue = param.defaultValue
            } else if param.required {
                throw ActionRecorderError.missingRequiredParameter(param.name)
            } else {
                rawValue = ""
            }
            escapedByName[param.name] = escapeDslString(rawValue)
        }

        let rendered = substituteTemplatePlaceholders(
            in: compiled.templateDsl,
            escapedValuesByName: escapedByName
        )

        let navigateTargets = try extractNavigateStringLiterals(from: rendered)
        for targetURL in navigateTargets {
            guard let safeURL = validateStrictHttpURL(targetURL) else {
                throw ActionRecorderError.unsafeURL(targetURL)
            }
            if zeroAiGuard.isBlocked(url: safeURL, policy: policy) {
                throw ActionRecorderError.zeroAiDomainBlocked(url: safeURL)
            }
            guard let origin = canonicalOrigin(for: safeURL),
                  allowedOriginSet.contains(origin)
            else {
                throw ActionRecorderError.disallowedNavigateOrigin(
                    url: safeURL,
                    origin: canonicalOrigin(for: safeURL) ?? targetURL
                )
            }
        }

        return rendered
    }

    /// Lexically scans `template` in exact lockstep with `crates/prism-dsl/src/lexer.rs`:
    /// - Skips single-line `//...\n` comments and nestable `(* ... *)` block comments outside strings.
    /// - Forbids unescaped `\n`/`\r`, invalid escape sequences, and unterminated strings/comments.
    /// - Guarantees every `{{param}}` placeholder occurs strictly inside a double-quoted DSL string literal
    ///   and references a valid (and optionally declared) parameter name.
    @discardableResult
    public nonisolated static func validateQuotedTemplatePlaceholders(
        in template: String,
        declaredParameterNames: Set<String>? = nil
    ) throws -> [String] {
        let bytes = Array(template.utf8)
        var i = 0
        var inString = false
        var blockCommentDepth = 0
        var placeholders: [String] = []

        while i < bytes.count {
            let b = bytes[i]

            if blockCommentDepth > 0 {
                if i + 1 < bytes.count && b == 0x28 /* '(' */ && bytes[i + 1] == 0x2A /* '*' */ {
                    blockCommentDepth += 1
                    i += 2
                } else if i + 1 < bytes.count && b == 0x2A /* '*' */ && bytes[i + 1] == 0x29 /* ')' */ {
                    blockCommentDepth -= 1
                    i += 2
                } else {
                    i += 1
                }
                continue
            }

            if inString {
                if b == 0x0A /* '\n' */ || b == 0x0D /* '\r' */ {
                    throw ActionRecorderError.coreExecutionFailed("DSL 範本字串字面量不可包含未跳脫的換行符號。")
                }
                if b == 0x5C /* '\\' */ {
                    guard i + 1 < bytes.count else {
                        throw ActionRecorderError.coreExecutionFailed("DSL 範本包含未閉合的跳脫序列。")
                    }
                    let esc = bytes[i + 1]
                    guard esc == 0x22 /* '"' */
                        || esc == 0x5C /* '\\' */
                        || esc == 0x6E /* 'n' */
                        || esc == 0x72 /* 'r' */
                        || esc == 0x74 /* 't' */
                    else {
                        throw ActionRecorderError.coreExecutionFailed("DSL 範本包含不合法的字串跳脫序列。")
                    }
                    i += 2
                    continue
                }
                if b == 0x22 /* '"' */ {
                    inString = false
                    i += 1
                    continue
                }
                if i + 1 < bytes.count && b == 0x7B /* '{' */ && bytes[i + 1] == 0x7B /* '{' */ {
                    let nameStart = i + 2
                    var scan = nameStart
                    var foundClose = false
                    while scan + 1 < bytes.count {
                        let cur = bytes[scan]
                        if cur == 0x22 /* '"' */ || cur == 0x5C /* '\\' */ || cur == 0x0A || cur == 0x0D {
                            break
                        }
                        if cur == 0x7D /* '}' */ && bytes[scan + 1] == 0x7D /* '}' */ {
                            foundClose = true
                            break
                        }
                        scan += 1
                    }
                    guard foundClose else {
                        throw ActionRecorderError.coreExecutionFailed("DSL 範本字串內包含未閉合的 '{{' 佔位符。")
                    }
                    let nameBytes = bytes[nameStart..<scan]
                    guard let name = String(bytes: nameBytes, encoding: .utf8),
                          isValidPlaceholderIdentifier(name)
                    else {
                        throw ActionRecorderError.coreExecutionFailed("DSL 範本包含無效的佔位符名稱。")
                    }
                    if let declared = declaredParameterNames, !declared.contains(name) {
                        throw ActionRecorderError.coreExecutionFailed("DSL 範本引用未宣告的參數佔位符：{{\(name)}}。")
                    }
                    placeholders.append(name)
                    i = scan + 2
                    continue
                }
                i += 1
            } else {
                if i + 1 < bytes.count && b == 0x2F /* '/' */ && bytes[i + 1] == 0x2F /* '/' */ {
                    i += 2
                    while i < bytes.count && bytes[i] != 0x0A /* '\n' */ {
                        i += 1
                    }
                    continue
                }
                if i + 1 < bytes.count && b == 0x28 /* '(' */ && bytes[i + 1] == 0x2A /* '*' */ {
                    blockCommentDepth = 1
                    i += 2
                    continue
                }
                if b == 0x22 /* '"' */ {
                    inString = true
                    i += 1
                    continue
                }
                if i + 1 < bytes.count && b == 0x7B /* '{' */ && bytes[i + 1] == 0x7B /* '{' */ {
                    throw ActionRecorderError.coreExecutionFailed("佔位符 '{{param}}' 必須嚴格位於雙引號 DSL 字串字面量內。")
                }
                i += 1
            }
        }

        if blockCommentDepth > 0 {
            throw ActionRecorderError.coreExecutionFailed("DSL 範本包含未閉合的區塊註解 '(*'。")
        }
        if inString {
            throw ActionRecorderError.coreExecutionFailed("DSL 範本包含未閉合的雙引號字串字面量。")
        }

        return placeholders
    }

    /// Lexically extracts the unescaped target URL of every `navigate "..."` statement in `dsl`,
    /// skipping comments and arbitrary whitespace strictly matching `crates/prism-dsl/src/lexer.rs`.
    public nonisolated static func extractNavigateStringLiterals(from dsl: String) throws -> [String] {
        let bytes = Array(dsl.utf8)
        var i = 0
        var urls: [String] = []

        func skipWhitespaceAndComments() throws {
            while i < bytes.count {
                let b = bytes[i]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    i += 1
                    continue
                }
                if i + 1 < bytes.count && b == 0x2F /* '/' */ && bytes[i + 1] == 0x2F /* '/' */ {
                    i += 2
                    while i < bytes.count && bytes[i] != 0x0A {
                        i += 1
                    }
                    continue
                }
                if i + 1 < bytes.count && b == 0x28 /* '(' */ && bytes[i + 1] == 0x2A /* '*' */ {
                    i += 2
                    var depth = 1
                    while depth > 0 {
                        guard i < bytes.count else {
                            throw ActionRecorderError.coreExecutionFailed("DSL 腳本包含未閉合的區塊註解 '(*'。")
                        }
                        if i + 1 < bytes.count && bytes[i] == 0x28 && bytes[i + 1] == 0x2A {
                            depth += 1
                            i += 2
                        } else if i + 1 < bytes.count && bytes[i] == 0x2A && bytes[i + 1] == 0x29 {
                            depth -= 1
                            i += 2
                        } else {
                            i += 1
                        }
                    }
                    continue
                }
                break
            }
        }

        func readStringLiteral() throws -> String {
            guard i < bytes.count, bytes[i] == 0x22 /* '"' */ else {
                throw ActionRecorderError.coreExecutionFailed("navigate 語句後必須緊接合法的雙引號字串字面量。")
            }
            i += 1
            var outBytes: [UInt8] = []
            while i < bytes.count {
                let b = bytes[i]
                if b == 0x22 /* '"' */ {
                    i += 1
                    guard let decoded = String(bytes: outBytes, encoding: .utf8) else {
                        throw ActionRecorderError.coreExecutionFailed("DSL 字串字面量包含無效 UTF-8 編碼。")
                    }
                    return decoded
                }
                if b == 0x0A || b == 0x0D {
                    throw ActionRecorderError.coreExecutionFailed("DSL 字串字面量不可包含未跳脫的換行符號。")
                }
                if b == 0x5C /* '\\' */ {
                    guard i + 1 < bytes.count else {
                        throw ActionRecorderError.coreExecutionFailed("DSL 字串字面量包含未閉合的跳脫序列。")
                    }
                    let esc = bytes[i + 1]
                    switch esc {
                    case 0x22 /* '"' */: outBytes.append(0x22)
                    case 0x5C /* '\\' */: outBytes.append(0x5C)
                    case 0x6E /* 'n' */: outBytes.append(0x0A)
                    case 0x72 /* 'r' */: outBytes.append(0x0D)
                    case 0x74 /* 't' */: outBytes.append(0x09)
                    default:
                        throw ActionRecorderError.coreExecutionFailed("DSL 字串字面量包含不合法的跳脫序列。")
                    }
                    i += 2
                    continue
                }
                outBytes.append(b)
                i += 1
            }
            throw ActionRecorderError.coreExecutionFailed("DSL 腳本包含未閉合的雙引號字串字面量。")
        }

        func isIdentStart(_ b: UInt8) -> Bool {
            (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F
        }

        func isIdentContinue(_ b: UInt8) -> Bool {
            isIdentStart(b) || (b >= 0x30 && b <= 0x39)
        }

        while true {
            try skipWhitespaceAndComments()
            guard i < bytes.count else { break }

            let b = bytes[i]
            if b == 0x22 /* '"' */ {
                _ = try readStringLiteral()
                continue
            }
            if isIdentStart(b) {
                let start = i
                i += 1
                while i < bytes.count && isIdentContinue(bytes[i]) {
                    i += 1
                }
                if let ident = String(bytes: bytes[start..<i], encoding: .utf8), ident == "navigate" {
                    try skipWhitespaceAndComments()
                    let targetURL = try readStringLiteral()
                    urls.append(targetURL)
                }
                continue
            }
            i += 1
        }

        return urls
    }

    private nonisolated static func isValidPlaceholderIdentifier(_ name: String) -> Bool {
        let scalars = Array(name.unicodeScalars)
        guard !scalars.isEmpty, scalars.count <= 32 else { return false }
        guard let first = scalars.first,
              (first.value >= 65 && first.value <= 90) || (first.value >= 97 && first.value <= 122)
        else {
            return false
        }
        return scalars.allSatisfy { s in
            (s.value >= 65 && s.value <= 90)
                || (s.value >= 97 && s.value <= 122)
                || (s.value >= 48 && s.value <= 57)
                || s.value == 95
        }
    }

    /// Single-pass scanner replacing `{{param_name}}` tokens so substituted values containing
    /// literal `{{other}}` sequences can never trigger second-order template expansion.
    public nonisolated static func substituteTemplatePlaceholders(
        in template: String,
        escapedValuesByName: [String: String]
    ) -> String {
        guard !escapedValuesByName.isEmpty, template.contains("{{") else {
            return template
        }

        var result = String()
        result.reserveCapacity(template.count + 32)
        var cursor = template.startIndex

        while cursor < template.endIndex {
            guard let openRange = template.range(of: "{{", range: cursor..<template.endIndex) else {
                result.append(contentsOf: template[cursor..<template.endIndex])
                break
            }
            result.append(contentsOf: template[cursor..<openRange.lowerBound])

            if let closeRange = template.range(of: "}}", range: openRange.upperBound..<template.endIndex) {
                let tokenName = String(template[openRange.upperBound..<closeRange.lowerBound])
                if let replacement = escapedValuesByName[tokenName] {
                    result.append(replacement)
                    cursor = closeRange.upperBound
                    continue
                }
            }

            result.append("{{")
            cursor = openRange.upperBound
        }

        return result
    }

    // MARK: - Safe Replay (Live CEF DOM Replay + Offline Rust `PrismCoreService.runDsl` Fallback)

    /// Deterministic risk-tier classification mirrored from `contracts/security/zero_ai_domains.toml`
    /// (`[red_tier_rules]`) so live CEF replay gates every high-risk action behind native human approval.
    public nonisolated static func evaluateRiskTier(for action: RecordedBrowserAction) -> RiskTier {
        if action.wasRedacted {
            return .red
        }
        switch action.kind {
        case .read, .scroll, .wait:
            return .green
        case let .click(_, selector, label):
            let combined = [label ?? "", selector ?? ""].joined(separator: " ")
            return containsRedTierKeyword(in: combined) ? .red : .yellow
        case let .type(_, _, fieldName, inputType, isSensitive):
            if isSensitive || isSensitiveField(fieldName: fieldName, inputType: inputType) {
                return .red
            }
            return .yellow
        case .select, .pressKey, .navigate:
            return .yellow
        }
    }

    private nonisolated static func containsRedTierKeyword(in raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }

        for cjk in redTierCjkKeywords where lower.contains(cjk) {
            return true
        }
        if lower.contains("type=\"submit\"") || lower.contains("type='submit'") || lower.contains("type=submit") {
            return true
        }

        // Tokenize ASCII runs so words like "display" or "replay" never false-positive on "pay".
        let normalizedTokens = lower.unicodeScalars.map { scalar -> Character in
            let v = scalar.value
            let isAsciiAlphaNum = (v >= 97 && v <= 122) || (v >= 48 && v <= 57)
            return isAsciiAlphaNum ? Character(scalar) : " "
        }
        let spaced = " " + String(normalizedTokens).split(separator: " ").joined(separator: " ") + " "
        for kw in redTierEnglishKeywords {
            if spaced.contains(" \(kw) ") {
                return true
            }
        }
        return false
    }

    /// Safely replays recorded interactions directly inside the live CEF tab via `liveExecutor`:
    /// 1. Statically verifies `allow_origins`, step budget (`<= 15`), zero redacted secrets,
    ///    Zero-AI domain hard-blocks, and lexical `navigate "..."` origin locks.
    /// 2. Enforces Red-Tier native human approval (`redActionEvaluator`, fail-closed when omitted
    ///    under `.strict` / `.criticalOnly`).
    /// 3. Executes each step sequentially with `Esc < 100ms` cancellation checks on every step & wait.
    @discardableResult
    public func replayLive(
        workflow: CompiledDslWorkflow,
        actions: [RecordedBrowserAction],
        liveExecutor: @escaping @MainActor (RecordedBrowserAction) async throws -> String,
        redActionEvaluator: (@MainActor (RecordedBrowserAction) async -> Bool)? = nil,
        policy: SecurityPolicyConfig = .safeDefault
    ) async throws -> WorkflowReplayOutcome {
        guard !actions.isEmpty else {
            throw ActionRecorderError.noRecordedActions
        }
        guard !workflow.concreteDsl.contains(RecordedBrowserAction.redactedPlaceholder),
              !actions.contains(where: \.wasRedacted)
        else {
            throw ActionRecorderError.containsRedactedSensitiveStep
        }

        let maxAllowedSteps = Int(Self.defaultMaxSteps)
        guard workflow.flattenedStepCount <= maxAllowedSteps else {
            throw ActionRecorderError.stepBudgetExceeded(
                recordedSteps: workflow.flattenedStepCount,
                maxAllowed: maxAllowedSteps
            )
        }
        guard actions.count <= maxAllowedSteps else {
            throw ActionRecorderError.stepBudgetExceeded(
                recordedSteps: actions.count,
                maxAllowed: maxAllowedSteps
            )
        }
        guard !workflow.allowOrigins.isEmpty else {
            throw ActionRecorderError.noAllowedOrigins
        }

        var allowedOriginSet = Set<String>()
        for rawOrigin in workflow.allowOrigins {
            guard let canonical = Self.canonicalOrigin(for: rawOrigin) else {
                throw ActionRecorderError.unsafeURL(rawOrigin)
            }
            if zeroAiGuard.isBlocked(url: canonical, policy: policy) {
                throw ActionRecorderError.zeroAiDomainBlocked(url: canonical)
            }
            allowedOriginSet.insert(canonical)
        }

        // Lexically verify the concrete DSL and every `navigate "..."` literal before executing step 1.
        _ = try Self.validateQuotedTemplatePlaceholders(in: workflow.concreteDsl)
        let dslNavigateTargets = try Self.extractNavigateStringLiterals(from: workflow.concreteDsl)
        for navURL in dslNavigateTargets {
            guard let safeURL = Self.validateStrictHttpURL(navURL) else {
                throw ActionRecorderError.unsafeURL(navURL)
            }
            if zeroAiGuard.isBlocked(url: safeURL, policy: policy) {
                throw ActionRecorderError.zeroAiDomainBlocked(url: safeURL)
            }
            guard let navOrigin = Self.canonicalOrigin(for: safeURL),
                  allowedOriginSet.contains(navOrigin)
            else {
                throw ActionRecorderError.disallowedNavigateOrigin(
                    url: safeURL,
                    origin: Self.canonicalOrigin(for: safeURL) ?? navURL
                )
            }
        }

        // Pre-flight check every recorded action for Zero-AI domains and allowed origin lock.
        for action in actions {
            if let pageURL = action.pageURL?.trimmingCharacters(in: .whitespacesAndNewlines),
               !pageURL.isEmpty
            {
                if zeroAiGuard.isBlocked(url: pageURL, policy: policy) {
                    throw ActionRecorderError.zeroAiDomainBlocked(url: pageURL)
                }
                if let origin = Self.canonicalOrigin(for: pageURL),
                   !allowedOriginSet.contains(origin)
                {
                    throw ActionRecorderError.disallowedNavigateOrigin(url: pageURL, origin: origin)
                }
            }
            if case let .navigate(rawURL) = action.kind {
                guard let safeURL = Self.validateStrictHttpURL(rawURL) else {
                    throw ActionRecorderError.unsafeURL(rawURL)
                }
                if zeroAiGuard.isBlocked(url: safeURL, policy: policy) {
                    throw ActionRecorderError.zeroAiDomainBlocked(url: safeURL)
                }
                guard let navOrigin = Self.canonicalOrigin(for: safeURL),
                      allowedOriginSet.contains(navOrigin)
                else {
                    throw ActionRecorderError.disallowedNavigateOrigin(
                        url: safeURL,
                        origin: Self.canonicalOrigin(for: safeURL) ?? rawURL
                    )
                }
            }
            if case let .wait(ms) = action.kind, ms > Self.maxSingleWaitMs {
                throw ActionRecorderError.waitDurationExceeded(
                    durationMs: ms,
                    maxAllowedMs: Self.maxSingleWaitMs
                )
            }
        }

        replayCancelled = false
        isReplaying = true
        defer { isReplaying = false }

        let startNanos = DispatchTime.now().uptimeNanoseconds
        var stepResults: [ActionResult] = []
        stepResults.reserveCapacity(actions.count)

        for (index, action) in actions.enumerated() {
            if Task.isCancelled || replayCancelled {
                throw ActionRecorderError.coreExecutionFailed("使用者已中止重播 (Esc)。")
            }

            let tier = Self.evaluateRiskTier(for: action)
            var approvalNote: String?
            if tier == .red {
                switch policy.redActionPolicy {
                case .expertAutoApprove:
                    approvalNote = "[expert-auto-approved]"
                case .strict, .criticalOnly:
                    let approved: Bool
                    if let redActionEvaluator {
                        approved = await redActionEvaluator(action)
                    } else {
                        // Fail-closed: never execute a Red-Tier action without explicit human approval.
                        approved = false
                    }
                    guard approved else {
                        throw ActionRecorderError.coreExecutionFailed(
                            "使用者已拒絕高風險紅燈操作：\(action.displaySummary)"
                        )
                    }
                }
            }

            if Task.isCancelled || replayCancelled {
                throw ActionRecorderError.coreExecutionFailed("使用者已中止重播 (Esc)。")
            }

            if case let .wait(durationMs) = action.kind {
                var remainingMs = Int(min(durationMs, Self.maxSingleWaitMs))
                while remainingMs > 0 {
                    if Task.isCancelled || replayCancelled {
                        throw ActionRecorderError.coreExecutionFailed("使用者已中止重播 (Esc)。")
                    }
                    let slice = min(50, remainingMs)
                    try? await Task.sleep(for: .milliseconds(slice))
                    remainingMs -= slice
                }
            }

            let detail = try await liveExecutor(action)
            let mergedMessage = approvalNote.map { "\($0) \(detail)" } ?? detail
            stepResults.append(
                ActionResult(
                    executed: true,
                    evaluatedTier: tier,
                    newAxtreeRev: UInt64(index + 1),
                    message: mergedMessage
                )
            )

            if index + 1 < actions.count {
                if case .wait = action.kind {
                    continue
                }
                try? await Task.sleep(for: .milliseconds(40))
            }
        }

        let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000_000)
        return WorkflowReplayOutcome(
            executedDsl: workflow.concreteDsl,
            stepResults: stepResults,
            elapsedMilliseconds: elapsedMs
        )
    }

    /// Executes a concrete `prism-dsl` workflow:
    /// - When `liveExecutor` is provided (live browser window), runs verified live CEF DOM replay
    ///   via `replayLive(...)` so active CEF tabs execute directly without `TargetNotFound`.
    /// - Otherwise falls back to offline Rust `PrismCoreService.runDsl` for backward compatibility.
    public func replay(
        dslSource: String,
        maxSteps: UInt8 = ActionRecorderEngine.defaultMaxSteps,
        coreService: PrismCoreService,
        workflow: CompiledDslWorkflow? = nil,
        actions: [RecordedBrowserAction]? = nil,
        liveExecutor: (@MainActor (RecordedBrowserAction) async throws -> String)? = nil,
        redActionEvaluator: (@MainActor (RecordedBrowserAction) async -> Bool)? = nil,
        policy: SecurityPolicyConfig? = nil
    ) async throws -> WorkflowReplayOutcome {
        if let liveExecutor {
            let resolvedActions = actions ?? recordedActions
            let resolvedWorkflow = workflow ?? lastCompiledWorkflow
            if let resolvedWorkflow, !resolvedActions.isEmpty {
                return try await replayLive(
                    workflow: resolvedWorkflow,
                    actions: resolvedActions,
                    liveExecutor: liveExecutor,
                    redActionEvaluator: redActionEvaluator,
                    policy: policy ?? coreService.getSecurityPolicy()
                )
            }
        }

        guard !dslSource.contains(RecordedBrowserAction.redactedPlaceholder) else {
            throw ActionRecorderError.containsRedactedSensitiveStep
        }

        let boundedSteps = max(1, min(Self.defaultMaxSteps, maxSteps))
        replayCancelled = false
        isReplaying = true
        defer { isReplaying = false }

        let startNanos = DispatchTime.now().uptimeNanoseconds
        let serviceRef = coreService

        let results: [ActionResult] = try await Task.detached(priority: .userInitiated) {
            do {
                return try serviceRef.runDsl(source: dslSource, maxSteps: boundedSteps)
            } catch {
                throw ActionRecorderError.coreExecutionFailed(error.localizedDescription)
            }
        }.value

        let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000_000)
        return WorkflowReplayOutcome(
            executedDsl: dslSource,
            stepResults: results,
            elapsedMilliseconds: elapsedMs
        )
    }

    /// Triggers immediate hardware emergency cancellation (`Esc < 100ms`) for both live replay
    /// and any active Rust `coreService` agent loop.
    public func cancelReplay(coreService: PrismCoreService? = nil) {
        replayCancelled = true
        coreService?.cancelActiveAgent()
        isReplaying = false
    }

    // MARK: - Sanitization & Validation Helpers

    /// Returns `true` when `fieldName` or `inputType` indicates a password, payment card, or secret token field.
    public nonisolated static func isSensitiveField(fieldName: String?, inputType: String?) -> Bool {
        if let inputType {
            let normalizedType = inputType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if sensitiveInputTypes.contains(normalizedType) {
                return true
            }
        }
        if let fieldName {
            let lowerName = fieldName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !lowerName.isEmpty {
                for keyword in sensitiveFieldKeywords where lowerName.contains(keyword) {
                    return true
                }
            }
        }
        return false
    }

    /// Extracts canonical `scheme://host[:port]` strictly conforming to `crates/prism-dsl/src/verifier.rs`.
    public nonisolated static func canonicalOrigin(for rawURL: String) -> String? {
        guard let safeURL = validateStrictHttpURL(rawURL),
              let components = URLComponents(string: safeURL),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty
        else {
            return nil
        }

        if let port = components.port {
            let isDefaultPort = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
            if !isDefaultPort {
                return "\(scheme)://\(host):\(port)"
            }
        }
        return "\(scheme)://\(host)"
    }

    /// Strictly validates `http://` / `https://` URLs with zero userinfo (`@`), backslashes, or control characters.
    public nonisolated static func validateStrictHttpURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == raw else { return nil }
        for scalar in trimmed.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F {
            return nil
        }

        let lower = trimmed.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else {
            return nil
        }
        let afterScheme = trimmed.dropFirst(lower.hasPrefix("https://") ? 8 : 7)
        let authority = afterScheme.prefix { ch in ch != "/" && ch != "?" && ch != "#" }
        guard !authority.isEmpty, !authority.contains("@"), !authority.contains("\\") else {
            return nil
        }

        guard let components = URLComponents(string: trimmed),
              let host = components.host, !host.isEmpty,
              components.user == nil,
              components.password == nil
        else {
            return nil
        }
        return trimmed
    }

    /// Escapes a string literal strictly matching `crates/prism-dsl/src/lexer.rs` (`\"`, `\\`, `\n`, `\r`, `\t`).
    public nonisolated static func escapeDslString(_ raw: String) -> String {
        var out = String()
        out.reserveCapacity(raw.count)
        for ch in raw {
            switch ch {
            case "\\":
                out.append("\\\\")
            case "\"":
                out.append("\\\"")
            case "\n":
                out.append("\\n")
            case "\r":
                out.append("\\r")
            case "\t":
                out.append("\\t")
            default:
                let isDisallowedControl = ch.unicodeScalars.allSatisfy { $0.value < 0x20 || $0.value == 0x7F }
                if !isDisallowedControl {
                    out.append(ch)
                }
            }
        }
        return out
    }

    private nonisolated static func stripControlChars(_ raw: String) -> String {
        String(raw.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
    }
}
