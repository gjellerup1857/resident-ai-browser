import CoreGraphics
import Foundation

// ============================================================================
// Project Prism for macOS — Native 44px Side Panel Rail State & Preferences
// ============================================================================

/// Canonical layout constants for the macOS Native Side Panel Rail (PRD §3 & §5 US-MAC-3).
public enum SidePanelMetrics: Sendable {
    /// Target alias exposed to Rust `PrismEngine`, `prism-mcp`, and Dual-Target CDP.
    public static let targetID: String = "@sidepanel"
    /// Width when the side panel is disabled or auto-hidden for full screen.
    public static let disabledWidth: CGFloat = 0
    /// Edge-collapsed handle width (`6px` right-edge grip).
    public static let collapsedEdgeWidth: CGFloat = 6
    /// Right-docked permanent icon rail width (`44px`).
    public static let railWidth: CGFloat = 44
    /// Default expanded content pane width (`380pt`).
    public static let defaultContentWidth: CGFloat = 380
    /// Minimum user-resizable content pane width (`280pt`).
    public static let minContentWidth: CGFloat = 280
    /// Maximum user-resizable content pane width (`640pt`).
    public static let maxContentWidth: CGFloat = 640
    /// Default safe initial URL when opening the side panel without an explicit target URL.
    public static let defaultInitialURL: String = "https://chatgpt.com"

    /// Clamps a requested content width strictly within `[minContentWidth, maxContentWidth]`.
    public static func clampedContentWidth(_ width: CGFloat) -> CGFloat {
        guard width.isFinite else { return defaultContentWidth }
        return min(max(width, minContentWidth), maxContentWidth)
    }
}

/// Visual and lifecycle layout modes for the Native Side Panel Rail.
public enum SidePanelLayoutMode: String, CaseIterable, Codable, Hashable, Sendable {
    /// Feature off or panel closed: `0pt` width, independent `PrismCefHostHandle` physically destroyed.
    case disabled
    /// Collapsed to a `6pt` right-edge reveal strip while preserving live side-panel session.
    case collapsedEdge
    /// Showing the `44pt` right-docked shortcut rail without the expanded content pane.
    case railOnly
    /// Showing both the `44pt` rail and the resizable `280...640pt` independent web content pane.
    case expanded

    /// Returns the total horizontal width occupied by the side panel for this layout mode.
    public func totalWidth(contentWidth: CGFloat) -> CGFloat {
        switch self {
        case .disabled:
            return SidePanelMetrics.disabledWidth
        case .collapsedEdge:
            return SidePanelMetrics.collapsedEdgeWidth
        case .railOnly:
            return SidePanelMetrics.railWidth
        case .expanded:
            return SidePanelMetrics.railWidth + SidePanelMetrics.clampedContentWidth(contentWidth)
        }
    }
}

/// A built-in or user-defined website shortcut pinned to the 44px Side Panel Rail.
/// Each pinned site navigates inside the Side Panel's isolated `PrismCefHostHandle`,
/// separate from main browser tab histories and views.
public struct SidePanelPinnedApp: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public var title: String
    public var url: String
    public var symbolName: String
    public let isBuiltIn: Bool

    public init(
        id: String,
        title: String,
        url: String,
        symbolName: String,
        isBuiltIn: Bool = false
    ) {
        self.id = id
        self.title = title
        self.url = AddressBarInputResolver.resolve(url)
        self.symbolName = symbolName
        self.isBuiltIn = isBuiltIn
    }

    /// Default built-in side-panel companion web apps (ChatGPT, Claude, Notes).
    public static let defaultBuiltInApps: [SidePanelPinnedApp] = [
        SidePanelPinnedApp(
            id: "builtin.chatgpt",
            title: "ChatGPT",
            url: "https://chatgpt.com",
            symbolName: "bubble.left.and.text.bubble.right",
            isBuiltIn: true
        ),
        SidePanelPinnedApp(
            id: "builtin.claude",
            title: "Claude",
            url: "https://claude.ai",
            symbolName: "sparkles",
            isBuiltIn: true
        ),
        SidePanelPinnedApp(
            id: "builtin.notes",
            title: "Notes",
            url: "https://www.notion.so",
            symbolName: "note.text",
            isBuiltIn: true
        ),
    ]

    /// Creates a custom user-defined website shortcut with safe URL normalization.
    public static func custom(
        id: String = "custom.\(UUID().uuidString.lowercased())",
        title: String,
        url: String,
        symbolName: String = "globe"
    ) -> SidePanelPinnedApp {
        let resolvedURL = AddressBarInputResolver.resolve(url)
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = trimmedTitle.isEmpty
            ? AddressBarInputResolver.displayTitle(for: resolvedURL)
            : trimmedTitle
        return SidePanelPinnedApp(
            id: id,
            title: finalTitle,
            url: resolvedURL,
            symbolName: symbolName,
            isBuiltIn: false
        )
    }
}

/// Serializable preference snapshot backing "Settings -> Appearance & Side Panel".
public struct SidePanelSettingsSnapshot: Equatable, Codable, Sendable {
    public var isFeatureEnabled: Bool
    public var defaultAiReadEnabled: Bool
    public var preferredContentWidth: CGFloat
    public var pinnedApps: [SidePanelPinnedApp]

    public init(
        isFeatureEnabled: Bool = true,
        defaultAiReadEnabled: Bool = true,
        preferredContentWidth: CGFloat = SidePanelMetrics.defaultContentWidth,
        pinnedApps: [SidePanelPinnedApp] = SidePanelPinnedApp.defaultBuiltInApps
    ) {
        self.isFeatureEnabled = isFeatureEnabled
        self.defaultAiReadEnabled = defaultAiReadEnabled
        self.preferredContentWidth = SidePanelMetrics.clampedContentWidth(preferredContentWidth)
        self.pinnedApps = pinnedApps
    }

    public static let defaultSettings = SidePanelSettingsSnapshot()
}

/// Cross-window broadcast channel synchronizing Settings ("Appearance & Side Panel")
/// one-click feature toggles and AI Read defaults across all open browser windows.
public enum SidePanelPreferencesBroadcast {
    public static let didChangeFeatureEnabledNotification = Notification.Name(
        "com.projectprism.browser.sidePanelFeatureEnabledDidChange"
    )
    public static let didChangeDefaultAiReadNotification = Notification.Name(
        "com.projectprism.browser.sidePanelDefaultAiReadDidChange"
    )
    public static let isEnabledUserInfoKey = "isEnabled"

    public static func postFeatureEnabledChanged(
        _ enabled: Bool,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeFeatureEnabledNotification,
            object: nil,
            userInfo: [isEnabledUserInfoKey: enabled]
        )
    }

    public static func postDefaultAiReadChanged(
        _ enabled: Bool,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeDefaultAiReadNotification,
            object: nil,
            userInfo: [isEnabledUserInfoKey: enabled]
        )
    }
}

/// Immutable state snapshot describing the current Native Side Panel Rail state.
public struct SidePanelState: Equatable, Sendable {
    /// Master toggle from "Settings -> Appearance & Side Panel".
    /// When `false`, the side panel is closed and its independent CEF host is physically destroyed.
    public var isFeatureEnabled: Bool
    /// Logical layout mode independent of transient full-screen auto-hide.
    public var layoutMode: SidePanelLayoutMode
    /// Expanded web content pane width in points (`280...640`).
    public var contentWidth: CGFloat
    /// Whether the owning macOS `NSWindow` is currently in native full-screen mode.
    public var isWindowFullScreen: Bool
    /// Whether a video (e.g., YouTube HTML5 player) is currently in full-screen mode.
    public var isVideoFullScreen: Bool
    /// Active URL loaded in the independent `@sidepanel` host (`nil` when physically closed).
    public var currentUrl: String?
    /// Active page title displayed in the compact side-panel header.
    public var currentTitle: String
    /// Whether AI agents and `prism-mcp` are permitted to read `@sidepanel`.
    public var isAiReadEnabled: Bool
    /// `true` iff a live, non-torn-down `PrismCefHostHandle` currently exists for `@sidepanel`.
    public var hasLiveWebContents: Bool
    /// Identifier of the currently selected pinned shortcut app, if any.
    public var activePinnedAppID: String?
    /// Ordered shortcuts displayed in the 44px rail.
    public var pinnedApps: [SidePanelPinnedApp]
    /// Cumulative ad/tracker requests blocked by Prism Shields inside `@sidepanel`.
    public var blockedRequestCount: Int
    /// Back/forward navigation availability for the independent `@sidepanel` history stack.
    public var canGoBack: Bool
    public var canGoForward: Bool
    public var isLoading: Bool
    /// User-visible error message when a navigation is blocked (e.g., Zero-AI domain or Taint).
    public var lastNavigationErrorMessage: String?

    public init(
        isFeatureEnabled: Bool = true,
        layoutMode: SidePanelLayoutMode = .disabled,
        contentWidth: CGFloat = SidePanelMetrics.defaultContentWidth,
        isWindowFullScreen: Bool = false,
        isVideoFullScreen: Bool = false,
        currentUrl: String? = nil,
        currentTitle: String = "Side Panel",
        isAiReadEnabled: Bool = true,
        hasLiveWebContents: Bool = false,
        activePinnedAppID: String? = nil,
        pinnedApps: [SidePanelPinnedApp] = SidePanelPinnedApp.defaultBuiltInApps,
        blockedRequestCount: Int = 0,
        canGoBack: Bool = false,
        canGoForward: Bool = false,
        isLoading: Bool = false,
        lastNavigationErrorMessage: String? = nil
    ) {
        self.isFeatureEnabled = isFeatureEnabled
        self.layoutMode = layoutMode
        self.contentWidth = SidePanelMetrics.clampedContentWidth(contentWidth)
        self.isWindowFullScreen = isWindowFullScreen
        self.isVideoFullScreen = isVideoFullScreen
        self.currentUrl = currentUrl
        self.currentTitle = currentTitle
        self.isAiReadEnabled = isAiReadEnabled
        self.hasLiveWebContents = hasLiveWebContents
        self.activePinnedAppID = activePinnedAppID
        self.pinnedApps = pinnedApps
        self.blockedRequestCount = blockedRequestCount
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.isLoading = isLoading
        self.lastNavigationErrorMessage = lastNavigationErrorMessage
    }

    /// `true` whenever either macOS window full-screen or video (YouTube) full-screen is active.
    public var isAutoHiddenForFullScreen: Bool {
        isWindowFullScreen || isVideoFullScreen
    }

    /// Whether the side panel view is visually presented to the user right now.
    public var isVisuallyVisible: Bool {
        isFeatureEnabled && layoutMode != .disabled && !isAutoHiddenForFullScreen
    }

    /// Effective layout mode actually rendered on screen after applying full-screen auto-hide.
    public var effectiveRenderedMode: SidePanelLayoutMode {
        isVisuallyVisible ? layoutMode : .disabled
    }

    /// Total horizontal width currently reserved in `WebContentContainerView`.
    public var effectiveTotalWidth: CGFloat {
        effectiveRenderedMode.totalWidth(contentWidth: contentWidth)
    }
}
