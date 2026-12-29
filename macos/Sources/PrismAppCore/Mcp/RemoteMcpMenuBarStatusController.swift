import AppKit
import Combine
import Foundation

// ============================================================================
// Project Prism for macOS — Native AppKit Menu Bar Remote MCP Kill Switch
// ============================================================================
// Pure native AppKit `NSStatusItem` controller (zero Electron, zero WebView):
// - Hidden completely when Remote MCP is inactive (consumes zero menu bar space).
// - Visible whenever a Remote MCP tunnel or remote client session is active,
//   displaying live platform/endpoint info, active connection count, one-click
//   HTTPS `/mcp` URL copy, and a red-accented emergency Kill Switch menu item.
// - Separates pure presentation state (`RemoteMcpMenuBarPresentation`) so unit
//   tests verify every state transition and Kill Switch callback safely without
//   touching `NSStatusBar.system`.

/// Semantic action category for an entry inside the Remote MCP menu bar dropdown.
public enum RemoteMcpMenuBarActionKind: String, Sendable, Equatable {
    case info = "info"
    case separator = "separator"
    case copyEndpoint = "copy_endpoint"
    case killSwitch = "kill_switch"
}

/// Pure, testable representation of a single `NSMenuItem` inside the Remote MCP status menu.
public struct RemoteMcpMenuBarItem: Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let actionKind: RemoteMcpMenuBarActionKind
    public let isEnabled: Bool
    public let isDestructive: Bool

    public init(
        id: String,
        title: String,
        actionKind: RemoteMcpMenuBarActionKind,
        isEnabled: Bool,
        isDestructive: Bool = false
    ) {
        self.id = id
        self.title = title
        self.actionKind = actionKind
        self.isEnabled = isEnabled
        self.isDestructive = isDestructive
    }
}

/// Pure, headless-testable view model describing the exact state of the macOS menu bar Kill Switch indicator.
public struct RemoteMcpMenuBarPresentation: Sendable, Equatable {
    public static let killSwitchTitle = "立即中斷遠端連線（Kill Switch）"
    public static let copyEndpointTitle = "複製 HTTPS /mcp URL"
    public static let defaultSymbolName = "antenna.radiowaves.left.and.right"

    public let isVisible: Bool
    public let statusBarTitle: String
    public let symbolName: String
    public let tooltip: String
    public let connectedPlatformLabel: String
    public let publicEndpointURL: String?
    public let tunnelID: String?
    public let activeConnectionCount: Int
    public let menuItems: [RemoteMcpMenuBarItem]

    public init(
        isVisible: Bool,
        statusBarTitle: String,
        symbolName: String,
        tooltip: String,
        connectedPlatformLabel: String,
        publicEndpointURL: String?,
        tunnelID: String?,
        activeConnectionCount: Int,
        menuItems: [RemoteMcpMenuBarItem]
    ) {
        self.isVisible = isVisible
        self.statusBarTitle = statusBarTitle
        self.symbolName = symbolName
        self.tooltip = tooltip
        self.connectedPlatformLabel = connectedPlatformLabel
        self.publicEndpointURL = publicEndpointURL
        self.tunnelID = tunnelID
        self.activeConnectionCount = activeConnectionCount
        self.menuItems = menuItems
    }

    /// Hidden presentation returned whenever Remote MCP is inactive.
    public static let hidden = RemoteMcpMenuBarPresentation(
        isVisible: false,
        statusBarTitle: "",
        symbolName: defaultSymbolName,
        tooltip: "",
        connectedPlatformLabel: "",
        publicEndpointURL: nil,
        tunnelID: nil,
        activeConnectionCount: 0,
        menuItems: []
    )

    /// Deterministically computes the menu bar presentation from live tunnel & connection state.
    public static func make(
        isTunnelRunning: Bool,
        status: RemoteMcpTunnelStatus?,
        activeClientCount: Int,
        connectedPlatformName: String? = nil
    ) -> RemoteMcpMenuBarPresentation {
        let clampedCount = max(0, activeClientCount)
        let isActive = isTunnelRunning || status != nil || clampedCount > 0
        guard isActive else {
            return .hidden
        }

        let trimmedPlatform = connectedPlatformName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let statusBarTitle = ""

        let providerLabel = status?.provider.displayName ?? "Remote MCP Gateway"
        let platformSummary: String
        if let trimmedPlatform, !trimmedPlatform.isEmpty {
            platformSummary = "\(trimmedPlatform) · \(providerLabel)"
        } else if let host = status?.publicHostname, !host.isEmpty {
            platformSummary = "\(providerLabel)（\(host)）"
        } else {
            platformSummary = providerLabel
        }

        let endpoint = status?.publicMcpEndpoint
        let tunnelID = status?.tunnelID

        var items: [RemoteMcpMenuBarItem] = [
            RemoteMcpMenuBarItem(
                id: "status-header",
                title: "連線通道：\(platformSummary)",
                actionKind: .info,
                isEnabled: false
            ),
            RemoteMcpMenuBarItem(
                id: "active-count",
                title: "活躍遠端連線數：\(clampedCount)",
                actionKind: .info,
                isEnabled: false
            ),
        ]

        if let endpoint, !endpoint.isEmpty {
            items.append(
                RemoteMcpMenuBarItem(
                    id: "endpoint-display",
                    title: "公開端點：\(endpoint)",
                    actionKind: .info,
                    isEnabled: false
                )
            )
        }

        if let tunnelID, !tunnelID.isEmpty {
            items.append(
                RemoteMcpMenuBarItem(
                    id: "tunnel-id-display",
                    title: "Tunnel ID：\(tunnelID)",
                    actionKind: .info,
                    isEnabled: false
                )
            )
        }

        items.append(
            RemoteMcpMenuBarItem(
                id: "sep-actions",
                title: "",
                actionKind: .separator,
                isEnabled: false
            )
        )

        items.append(
            RemoteMcpMenuBarItem(
                id: "copy-endpoint",
                title: copyEndpointTitle,
                actionKind: .copyEndpoint,
                isEnabled: endpoint?.isEmpty == false
            )
        )

        items.append(
            RemoteMcpMenuBarItem(
                id: "sep-killswitch",
                title: "",
                actionKind: .separator,
                isEnabled: false
            )
        )

        items.append(
            RemoteMcpMenuBarItem(
                id: "kill-switch",
                title: killSwitchTitle,
                actionKind: .killSwitch,
                isEnabled: true,
                isDestructive: true
            )
        )

        let tooltipEndpoint = endpoint ?? "127.0.0.1"
        let tooltip = "Project Prism Remote MCP 連線中 — \(platformSummary) (\(tooltipEndpoint))；點擊展開 Kill Switch"

        return RemoteMcpMenuBarPresentation(
            isVisible: true,
            statusBarTitle: statusBarTitle,
            symbolName: defaultSymbolName,
            tooltip: tooltip,
            connectedPlatformLabel: platformSummary,
            publicEndpointURL: endpoint,
            tunnelID: tunnelID,
            activeConnectionCount: clampedCount,
            menuItems: items
        )
    }
}

/// Non-isolated cancellation holder so `@MainActor` `RemoteMcpMenuBarStatusController` releases
/// Combine subscriptions cleanly in `deinit` under Swift 6 strict concurrency.
private final class MenuBarSubscriptionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancellable: AnyCancellable?

    func store(_ cancellable: AnyCancellable?) {
        lock.lock()
        let previous = self.cancellable
        self.cancellable = cancellable
        lock.unlock()
        previous?.cancel()
    }

    func cancel() {
        store(nil)
    }

    deinit {
        cancel()
    }
}

/// Native AppKit `NSStatusItem` controller for the macOS top menu bar Remote MCP Kill Switch indicator.
@MainActor
public final class RemoteMcpMenuBarStatusController: NSObject {
    public private(set) var presentation: RemoteMcpMenuBarPresentation = .hidden
    public private(set) var lastCopiedEndpointURL: String?

    public var connectedPlatformName: String? {
        didSet {
            syncFromTunnelController()
        }
    }

    /// Callback invoked on emergency Kill Switch to revoke OAuth 2.1 session tokens.
    public var onRevokeSessionTokens: (() async -> Void)?

    private let tunnelController: RemoteMcpTunnelController
    private let installSystemStatusBarItem: Bool
    private let subscriptionBox = MenuBarSubscriptionBox()
    private var statusItem: NSStatusItem?

    public init(
        tunnelController: RemoteMcpTunnelController = .shared,
        installSystemStatusBarItem: Bool = true,
        connectedPlatformName: String? = nil,
        onRevokeSessionTokens: (() async -> Void)? = nil
    ) {
        self.tunnelController = tunnelController
        self.installSystemStatusBarItem = installSystemStatusBarItem
        self.connectedPlatformName = connectedPlatformName
        self.onRevokeSessionTokens = onRevokeSessionTokens
        super.init()

        let cancellable = tunnelController.$isRunning
            .combineLatest(tunnelController.$status, tunnelController.$activeRemoteClientCount)
            .receive(on: RunLoop.main)
            .sink { [weak self] isRunning, status, clientCount in
                self?.applyState(
                    isTunnelRunning: isRunning,
                    status: status,
                    activeClientCount: clientCount
                )
            }
        subscriptionBox.store(cancellable)
        syncFromTunnelController()
    }

    /// Recomputes presentation directly from the bound `RemoteMcpTunnelController`.
    public func syncFromTunnelController() {
        applyState(
            isTunnelRunning: tunnelController.isRunning,
            status: tunnelController.status,
            activeClientCount: tunnelController.activeRemoteClientCount
        )
    }

    /// Applies an explicit runtime snapshot and updates (or removes) the native `NSStatusItem`.
    public func applyState(
        isTunnelRunning: Bool,
        status: RemoteMcpTunnelStatus?,
        activeClientCount: Int
    ) {
        let next = RemoteMcpMenuBarPresentation.make(
            isTunnelRunning: isTunnelRunning,
            status: status,
            activeClientCount: activeClientCount,
            connectedPlatformName: connectedPlatformName
        )
        presentation = next
        renderStatusItem(for: next)
    }

    /// Copies the active public HTTPS `/mcp` endpoint URL to the specified pasteboard (defaults to `.general`).
    @discardableResult
    public func copyPublicEndpointToPasteboard(_ pasteboard: NSPasteboard = .general) -> Bool {
        guard let endpoint = presentation.publicEndpointURL, !endpoint.isEmpty else {
            return false
        }
        pasteboard.clearContents()
        let ok = pasteboard.setString(endpoint, forType: .string)
        if ok {
            lastCopiedEndpointURL = endpoint
        }
        return ok
    }

    /// Executes the emergency Kill Switch: immediately kills the tunnel child process, revokes OAuth tokens,
    /// resets active client counts, and hides the menu bar indicator.
    public func performKillSwitch() async {
        await tunnelController.triggerKillSwitch(revokeSessionTokens: onRevokeSessionTokens)
        syncFromTunnelController()
    }

    /// Removes the native `NSStatusItem` and cancels subscriptions cleanly on app termination.
    public func teardown() {
        subscriptionBox.cancel()
        removeSystemStatusItemIfNeeded()
        presentation = .hidden
    }

    // MARK: - AppKit Menu Bar Rendering

    private func renderStatusItem(for model: RemoteMcpMenuBarPresentation) {
        guard installSystemStatusBarItem else { return }

        guard model.isVisible else {
            removeSystemStatusItemIfNeeded()
            return
        }

        let item: NSStatusItem
        if let existing = statusItem {
            item = existing
            item.length = NSStatusItem.squareLength
        } else {
            item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            statusItem = item
        }

        if let button = item.button {
            let accessibilityLabel = model.connectedPlatformLabel.isEmpty
                ? "Remote MCP 已連線"
                : "Remote MCP 已連線：\(model.connectedPlatformLabel)"
            if let symbolImage = NSImage(
                systemSymbolName: model.symbolName,
                accessibilityDescription: accessibilityLabel
            ) {
                symbolImage.isTemplate = true
                button.image = symbolImage
                button.imagePosition = .imageOnly
            }
            button.title = ""
            button.attributedTitle = NSAttributedString(string: "")
            button.toolTip = model.tooltip
        }

        item.menu = buildNativeMenu(for: model)
    }

    private func removeSystemStatusItemIfNeeded() {
        guard let existing = statusItem else { return }
        NSStatusBar.system.removeStatusItem(existing)
        statusItem = nil
    }

    /// Builds a pure AppKit `NSMenu` corresponding 1:1 to `RemoteMcpMenuBarPresentation.menuItems`.
    public func buildNativeMenu(for model: RemoteMcpMenuBarPresentation) -> NSMenu {
        let menu = NSMenu(title: "Remote MCP")
        menu.autoenablesItems = false

        for entry in model.menuItems {
            switch entry.actionKind {
            case .separator:
                menu.addItem(.separator())

            case .info:
                let item = NSMenuItem(title: entry.title, action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)

            case .copyEndpoint:
                let item = NSMenuItem(
                    title: entry.title,
                    action: #selector(handleCopyEndpointMenuItem(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.isEnabled = entry.isEnabled
                if let image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil) {
                    image.isTemplate = true
                    item.image = image
                }
                menu.addItem(item)

            case .killSwitch:
                let item = NSMenuItem(
                    title: entry.title,
                    action: #selector(handleKillSwitchMenuItem(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.isEnabled = entry.isEnabled
                let attrs: [NSAttributedString.Key: Any] = [
                    .foregroundColor: NSColor.systemRed,
                    .font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize),
                ]
                item.attributedTitle = NSAttributedString(string: entry.title, attributes: attrs)
                if let symbol = NSImage(systemSymbolName: "xmark.octagon.fill", accessibilityDescription: nil) {
                    let config = NSImage.SymbolConfiguration(paletteColors: [.systemRed])
                    item.image = symbol.withSymbolConfiguration(config) ?? symbol
                }
                menu.addItem(item)
            }
        }

        return menu
    }

    @objc private func handleCopyEndpointMenuItem(_ sender: Any?) {
        _ = copyPublicEndpointToPasteboard(.general)
    }

    @objc private func handleKillSwitchMenuItem(_ sender: Any?) {
        Task { @MainActor [weak self] in
            await self?.performKillSwitch()
        }
    }
}
