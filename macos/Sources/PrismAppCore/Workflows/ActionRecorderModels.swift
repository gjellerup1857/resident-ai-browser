import Foundation
import PrismCoreService

// ============================================================================
// Project Prism for macOS — Watch-Me-Once Action Recorder & DSL Workflow Models
// ============================================================================
// Pure Swift 6 domain models for recording real browser interactions, parameterizing
// recorded inputs, compiling strictly conforming `contracts/dsl/browser_action_dsl.ebnf`
// scripts, and exposing zero-code Web-to-MCP tools.
//
// Security invariants:
// - Sensitive field values (passwords, credit cards, OTPs, tokens) are NEVER stored
//   in plaintext inside `RecordedBrowserAction`, compiled DSL, or persisted JSON.
// - Zero-AI sensitive domains (aligned with `contracts/security/zero_ai_domains.toml`)
//   are strictly hard-blocked from recording and replay.
// - Flattened step budget strictly respects `maxSteps <= 15` (contract default ceiling).

/// Target browser surface for a recorded interaction or compiled DSL script.
public enum RecordedTargetSurface: String, Codable, Sendable, Equatable, Hashable {
    case activeTab = "@active_tab"
    case sidePanel = "@sidepanel"

    public var dslLiteral: String { rawValue }
}

/// Scroll direction matching `contracts/dsl/browser_action_dsl.ebnf`.
public enum RecordedScrollDirection: String, Codable, Sendable, Equatable, Hashable {
    case up
    case down
}

/// Raw browser interaction captured while Watch-Me-Once recording is active.
public enum RecordedInteractionKind: Sendable, Codable, Equatable, Hashable {
    case click(nodeId: UInt32, selector: String?, label: String?)
    case type(
        nodeId: UInt32,
        text: String,
        fieldName: String?,
        inputType: String?,
        isSensitive: Bool
    )
    case select(nodeId: UInt32, value: String, label: String?)
    case scroll(direction: RecordedScrollDirection, amount: UInt32)
    case pressKey(key: String)
    case navigate(url: String)
    case wait(durationMs: UInt64)
    case read(mode: RecordedReadMode)
}

/// Read mode matching `read ( "reader" | "axtree" ) ;` in `browser_action_dsl.ebnf`.
public enum RecordedReadMode: String, Codable, Sendable, Equatable, Hashable {
    case reader
    case axtree
}

/// A single sanitized interaction recorded during a Watch-Me-Once session.
public struct RecordedBrowserAction: Identifiable, Sendable, Codable, Equatable, Hashable {
    public static let redactedPlaceholder = "[REDACTED]"

    public let id: UUID
    public let timestamp: Date
    public let pageURL: String?
    public let target: RecordedTargetSurface
    public var kind: RecordedInteractionKind
    /// `true` when the captured input came from a password/payment/secret field and its raw value was scrubbed.
    public let wasRedacted: Bool

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        pageURL: String? = nil,
        target: RecordedTargetSurface = .activeTab,
        kind: RecordedInteractionKind,
        wasRedacted: Bool = false
    ) {
        self.id = id
        self.timestamp = timestamp
        self.pageURL = pageURL
        self.target = target
        self.kind = kind
        self.wasRedacted = wasRedacted
    }

    /// Concise Traditional Chinese summary suitable for the native Workflow Recorder timeline.
    public var displaySummary: String {
        switch kind {
        case .click(let nodeId, let selector, let label):
            if let label, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "點擊「\(label)」(#\(nodeId))"
            }
            if let selector, !selector.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "點擊 \(selector) (#\(nodeId))"
            }
            return "點擊節點 #\(nodeId)"
        case .type(let nodeId, let text, let fieldName, _, _):
            let fieldDesc = fieldName.flatMap {
                let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : "「\(t)」"
            } ?? "欄位 #\(nodeId)"
            if wasRedacted {
                return "於 \(fieldDesc) 輸入敏感資料（已遮蔽）"
            }
            return "於 \(fieldDesc) 輸入「\(text)」"
        case .select(let nodeId, let value, let label):
            let fieldDesc = label.flatMap {
                let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : "「\(t)」"
            } ?? "下拉選單 #\(nodeId)"
            return "在 \(fieldDesc) 選擇「\(value)」"
        case .scroll(let direction, let amount):
            let dir = (direction == .up) ? "向上" : "向下"
            return "\(dir)捲動 \(amount)px"
        case .pressKey(let key):
            return "按下按鍵 \(key)"
        case .navigate(let url):
            return "前往 \(url)"
        case .wait(let durationMs):
            return "等待 \(durationMs) ms"
        case .read(let mode):
            return mode == .reader ? "讀取頁面摘要 (reader)" : "讀取互動節點樹 (axtree)"
        }
    }

    /// Returns whether this action carries a non-sensitive string value eligible for parameterization.
    public var parameterizableValue: String? {
        guard !wasRedacted else { return nil }
        switch kind {
        case .type(_, let text, _, _, let isSensitive):
            return isSensitive ? nil : text
        case .select(_, let value, _):
            return value
        case .navigate(let url):
            return url
        default:
            return nil
        }
    }
}

/// Declares an input parameter bound to a recorded step (rendered as `{{name}}` in the DSL template
/// and exported as an MCP JSON Schema property).
public struct WorkflowParameter: Identifiable, Sendable, Codable, Equatable, Hashable {
    public let id: UUID
    /// Identifier matching `^[a-z][a-z0-9_]{0,31}$` (e.g. `"sku"`, `"order_id"`).
    public var name: String
    /// Human-readable display label (e.g. `"商品編號"`).
    public var label: String
    /// Description surfaced in the generated MCP tool JSON Schema.
    public var description: String
    /// Optional default value used for preview or one-click local replay.
    public var defaultValue: String
    /// Whether callers must supply this parameter when invoking the MCP tool.
    public var required: Bool
    /// ID of the `RecordedBrowserAction` whose literal value is replaced by `{{name}}`.
    public let boundActionID: UUID

    public init(
        id: UUID = UUID(),
        name: String,
        label: String = "",
        description: String = "",
        defaultValue: String = "",
        required: Bool = true,
        boundActionID: UUID
    ) {
        self.id = id
        self.name = name
        self.label = label.isEmpty ? name : label
        self.description = description
        self.defaultValue = defaultValue
        self.required = required
        self.boundActionID = boundActionID
    }

    /// Placeholder token embedded inside a parameterized DSL template (`{{name}}`).
    public var placeholderToken: String {
        "{{\(name)}}"
    }

    /// Validates that `raw` is a clean snake_case parameter identifier safe for JSON Schema & template substitution.
    public static func sanitizeName(_ raw: String) -> String? {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        guard !trimmed.isEmpty, trimmed.count <= 32 else { return nil }
        let scalars = Array(trimmed.unicodeScalars)
        guard let first = scalars.first,
              (first.value >= 97 && first.value <= 122) // a...z
        else {
            return nil
        }
        let validRest = scalars.allSatisfy { scalar in
            (scalar.value >= 97 && scalar.value <= 122)
                || (scalar.value >= 48 && scalar.value <= 57)
                || scalar.value == 95 // '_'
        }
        return validRest ? trimmed : nil
    }
}

/// Output produced by compiling a recorded workflow into `contracts/dsl/browser_action_dsl.ebnf`.
public struct CompiledDslWorkflow: Sendable, Codable, Equatable {
    /// Strict `prism-dsl` script with default/concrete values substituted (ready for immediate static verification & replay).
    public let concreteDsl: String
    /// Parameterized `prism-dsl` template containing `{{param}}` placeholders for registered MCP tools.
    public let templateDsl: String
    /// Deduplicated canonical `scheme://host[:port]` origins declared in `policy.allow_origins`.
    public let allowOrigins: [String]
    /// Exact flattened step count after expanding all `repeat` blocks (strictly `<= maxSteps`).
    public let flattenedStepCount: Int
    /// Declared `policy.max_steps` ceiling (strictly `1...15` by default).
    public let maxSteps: UInt8
    /// Number of consecutive identical actions compressed into bounded `repeat` blocks.
    public let compressedRepeatCount: Int
    /// Ordered parameter definitions extracted for this workflow.
    public let parameters: [WorkflowParameter]
    /// Non-blocking warnings (e.g. redacted sensitive inputs or coalesced keystrokes).
    public let warnings: [String]

    public init(
        concreteDsl: String,
        templateDsl: String,
        allowOrigins: [String],
        flattenedStepCount: Int,
        maxSteps: UInt8,
        compressedRepeatCount: Int,
        parameters: [WorkflowParameter],
        warnings: [String] = []
    ) {
        self.concreteDsl = concreteDsl
        self.templateDsl = templateDsl
        self.allowOrigins = allowOrigins
        self.flattenedStepCount = flattenedStepCount
        self.maxSteps = maxSteps
        self.compressedRepeatCount = compressedRepeatCount
        self.parameters = parameters
        self.warnings = warnings
    }
}

/// Result returned after executing a compiled DSL workflow through `PrismCoreService.runDsl`.
public struct WorkflowReplayOutcome: Sendable, Equatable {
    public let executedDsl: String
    public let stepResults: [ActionResult]
    public let executedStepCount: Int
    public let elapsedMilliseconds: Int

    public init(
        executedDsl: String,
        stepResults: [ActionResult],
        elapsedMilliseconds: Int
    ) {
        self.executedDsl = executedDsl
        self.stepResults = stepResults
        self.executedStepCount = stepResults.count
        self.elapsedMilliseconds = elapsedMilliseconds
    }
}

/// Typed, user-presentable errors raised during Watch-Me-Once recording, DSL compilation, or replay.
public enum ActionRecorderError: Error, LocalizedError, Sendable, Equatable {
    case zeroAiDomainBlocked(url: String)
    case notRecording
    case noRecordedActions
    case invalidNodeId(UInt32)
    case unsafeURL(String)
    case noAllowedOrigins
    case stepBudgetExceeded(recordedSteps: Int, maxAllowed: Int)
    case waitDurationExceeded(durationMs: UInt64, maxAllowedMs: UInt64)
    case totalWaitDurationExceeded(totalMs: UInt64, maxAllowedMs: UInt64)
    case invalidParameterName(String)
    case duplicateParameterName(String)
    case actionNotParameterizable(UUID)
    case missingRequiredParameter(String)
    case disallowedNavigateOrigin(url: String, origin: String)
    case containsRedactedSensitiveStep
    case coreExecutionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .zeroAiDomainBlocked(let url):
            return "基於 Zero-AI 敏感網域保護，已禁止錄製或重播此頁面：\(url)"
        case .notRecording:
            return "目前尚未開始操作錄製。"
        case .noRecordedActions:
            return "尚未錄製任何可編譯的瀏覽器操作。"
        case .invalidNodeId(let id):
            return "無效的互動節點編號（#\(id)，必須大於 0）。"
        case .unsafeURL(let url):
            return "拒絕不安全的網址（僅允許 http:// 或 https:// 且不可含認證資訊）：\(url)"
        case .noAllowedOrigins:
            return "無法推導合法的 allow_origins 網站來源，請在一般 http/https 網頁中錄製。"
        case .stepBudgetExceeded(let recorded, let maxAllowed):
            return "錄製操作展開後共 \(recorded) 步，超過安全步數上限（\(maxAllowed) 步）。請精簡步驟後再試。"
        case .waitDurationExceeded(let durationMs, let maxAllowedMs):
            return "單次等待時間（\(durationMs) ms）超過上限（\(maxAllowedMs) ms）。"
        case .totalWaitDurationExceeded(let totalMs, let maxAllowedMs):
            return "總等待時間（\(totalMs) ms）超過上限（\(maxAllowedMs) ms）。"
        case .invalidParameterName(let raw):
            return "參數名稱「\(raw)」無效，僅可使用小寫英文字母開頭加上數字與底線（例如 sku 或 order_id）。"
        case .duplicateParameterName(let name):
            return "參數名稱「\(name)」重複，請使用不同名稱。"
        case .actionNotParameterizable(let id):
            return "步驟（\(id.uuidString)）不支援變數參數化或為敏感遮蔽欄位。"
        case .missingRequiredParameter(let name):
            return "缺少必要參數「\(name)」。"
        case .disallowedNavigateOrigin(let url, let origin):
            return "導覽目標「\(url)」的來源（\(origin)）不在 policy.allow_origins 允許清單內。"
        case .containsRedactedSensitiveStep:
            return "此錄製流程包含已遮蔽的密碼或敏感欄位，請移除該步驟或由使用者手動輸入後再重播。"
        case .coreExecutionFailed(let detail):
            return "執行 prism-dsl 腳本失敗：\(detail)"
        }
    }
}
