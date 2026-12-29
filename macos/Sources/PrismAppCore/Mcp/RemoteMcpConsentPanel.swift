import AppKit
import Foundation

// ============================================================================
// Project Prism for macOS — Native AppKit OAuth 2.1 Remote Consent NSPanel
// ============================================================================
// Presents an unforgeable native macOS `NSPanel` whenever a remote cloud/web
// MCP client requests OAuth 2.1 authorization. Defaults to least-privilege
// (`prism:read` only); write (`prism:act`) and debug (`prism:debug`) scopes
// require explicit user opt-in checkboxes.

/// OAuth 2.1 least-privilege scope options mirrored from Rust `crates/prism-mcp/src/oauth.rs`.
public enum RemoteMcpOAuthScope: String, CaseIterable, Identifiable, Sendable, Hashable {
    case read = "prism:read"
    case act = "prism:act"
    case debug = "prism:debug"

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .read:
            return "讀取分頁與內容（prism:read）"
        case .act:
            return "操作分頁與執行工作流（prism:act）"
        case .debug:
            return "除錯主控台、網路與截圖（prism:debug）"
        }
    }
}

/// Request payload displayed in `RemoteMcpConsentPanel`.
public struct RemoteMcpConsentRequest: Sendable, Equatable {
    public let requestID: String
    public let clientName: String
    public let redirectDomain: String
    public let requestedScopes: [RemoteMcpOAuthScope]
    public let tokenTTLMinutes: Int

    public init(
        requestID: String,
        clientName: String,
        redirectDomain: String,
        requestedScopes: [RemoteMcpOAuthScope],
        tokenTTLMinutes: Int = 30
    ) {
        self.requestID = requestID
        self.clientName = clientName
        self.redirectDomain = redirectDomain
        self.requestedScopes = requestedScopes
        self.tokenTTLMinutes = tokenTTLMinutes
    }
}

/// User decision returned by `RemoteMcpConsentPanel`.
public struct RemoteMcpConsentDecision: Sendable, Equatable {
    public let approved: Bool
    public let approvedScopes: [RemoteMcpOAuthScope]

    public init(approved: Bool, approvedScopes: [RemoteMcpOAuthScope]) {
        self.approved = approved
        self.approvedScopes = approvedScopes
    }

    public static let denied = RemoteMcpConsentDecision(approved: false, approvedScopes: [])
}

/// Presents a native modal `NSAlert` / `NSPanel` with scope checkboxes (defaulting strictly
/// to `prism:read` only, never pre-checking `prism:act`).
@MainActor
public enum RemoteMcpConsentPanel {
    /// Computes the safe default pre-checked scopes for a consent dialog:
    /// ONLY `prism:read` is pre-checked by default; `prism:act` and `prism:debug` require explicit clicks.
    public static func defaultPrecheckedScopes(
        from requested: [RemoteMcpOAuthScope]
    ) -> Set<RemoteMcpOAuthScope> {
        requested.contains(.read) ? [.read] : []
    }

    /// Presents the native consent panel synchronously on the main actor.
    public static func present(_ request: RemoteMcpConsentRequest) -> RemoteMcpConsentDecision {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "允許遠端 AI 連線至 Project Prism？"
        alert.informativeText = """
        外部客戶端「\(request.clientName)」要求透過 Remote MCP OAuth 2.1 連線至你的本機瀏覽器。
        回呼網域：\(request.redirectDomain)
        短期憑證效期：\(request.tokenTTLMinutes) 分鐘（隨時可於工具列一鍵撤銷）

        所有操作仍受 Zero-AI 敏感網域封鎖與紅燈確認保護。
        """

        let defaultChecked = defaultPrecheckedScopes(from: request.requestedScopes)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.frame = NSRect(x: 0, y: 0, width: 340, height: CGFloat(max(1, request.requestedScopes.count) * 24 + 8))

        var checkboxes: [(RemoteMcpOAuthScope, NSButton)] = []
        for scope in request.requestedScopes {
            let button = NSButton(checkboxWithTitle: scope.displayTitle, target: nil, action: nil)
            button.state = defaultChecked.contains(scope) ? .on : .off
            stack.addArrangedSubview(button)
            checkboxes.append((scope, button))
        }
        alert.accessoryView = stack

        alert.addButton(withTitle: "核准連線")
        alert.addButton(withTitle: "拒絕")

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else {
            return .denied
        }

        let granted = checkboxes
            .filter { $0.1.state == .on }
            .map(\.0)
        guard !granted.isEmpty else {
            return .denied
        }
        return RemoteMcpConsentDecision(approved: true, approvedScopes: granted)
    }
}
